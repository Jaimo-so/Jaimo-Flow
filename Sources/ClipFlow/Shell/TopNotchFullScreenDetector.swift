import AppKit
import CoreGraphics

enum TopNotchFullScreenDetector {
    struct Screen {
        let frame: CGRect
        let safeAreaTop: CGFloat
    }

    struct Window {
        let bounds: CGRect
        let ownerPID: pid_t
        let layer: Int
        var isSystemSurface = false
        var isMenuBar = false
        var alpha: CGFloat = 1
    }

    private static let systemBundleIDs: Set<String> = [
        "com.apple.dock", "com.apple.dock.helper", "com.apple.dock.extra",
        "com.apple.controlcenter", "com.apple.systemuiserver",
        "com.apple.WindowManager", "com.apple.wallpaper.agent", "com.apple.loginwindow",
        "com.apple.coreservices.uiagent", "com.apple.notificationcenterui",
        "com.apple.screencaptureui", "com.apple.universalcontrol",
        "com.apple.AirPlayUIAgent", "com.apple.TextInputUI.xpc.CursorUIViewService",
        "com.apple.talagent", "com.apple.ViewBridgeAuxiliary",
        "com.apple.Spotlight", "com.apple.OSDUIHelper"
    ]
    private static let systemBundlePrefixes: [String] = [
        "com.apple.dock."
    ]
    private static let systemOwnerNames: Set<String> = [
        "Dock", "程序坞", "DockHelper", "程序坞附加项",
        "Control Center", "ControlCenter", "控制中心",
        "SystemUIServer", "WindowServer", "Window Server", "窗口服务器",
        "Window Manager", "WindowManager",
        "Wallpaper", "WallpaperAgent", "墙纸",
        "Notification Center", "NotificationCenter", "通知中心",
        "Spotlight", "聚焦", "CoreServicesUIAgent", "屏幕截图", "loginwindow"
    ]

    private static let normalLayer = Int(CGWindowLevelForKey(.normalWindow))
    private static let utilityLayer = Int(CGWindowLevelForKey(.utilityWindow))
    private static let mainMenuLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    private static let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))

    static func isEligibleFullScreenLayer(_ layer: Int) -> Bool {
        (layer >= normalLayer && layer <= utilityLayer)
            || layer == statusLayer
            || layer == screenSaverLayer
    }

    private static func isSystemBundleID(_ bundleID: String) -> Bool {
        systemBundleIDs.contains(bundleID) || systemBundlePrefixes.contains { bundleID.hasPrefix($0) }
    }

    @MainActor
    static func current() -> Bool {
        let screens = NSScreen.screens.map { Screen(frame: $0.frame, safeAreaTop: $0.safeAreaInsets.top) }
        guard !screens.isEmpty,
              let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        var bundleCache: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier { bundleCache[app.processIdentifier] = id }
        }
        let windows = entries.compactMap { entry -> Window? in
            guard let dictionary = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int else { return nil }
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            let bundleID: String
            if let cached = bundleCache[pid] {
                bundleID = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
                bundleCache[pid] = resolved
                bundleID = resolved
            }
            let system = (!bundleID.isEmpty && isSystemBundleID(bundleID)) || systemOwnerNames.contains(owner)
            return Window(bounds: bounds, ownerPID: pid, layer: layer, isSystemSurface: system,
                          isMenuBar: layer == mainMenuLayer || (system && layer == statusLayer),
                          alpha: entry[kCGWindowAlpha as String] as? CGFloat ?? 1)
        }
        return isAnyScreenFullScreen(screens: screens, windows: windows, selfPID: ProcessInfo.processInfo.processIdentifier)
    }

    static func isAnyScreenFullScreen(screens: [Screen], windows: [Window], selfPID: pid_t) -> Bool {
        // AppKit anchors its coordinate system at the primary display even when another display is active.
        guard let primary = screens.first(where: { $0.frame.origin == .zero }) else { return false }
        let tolerance: CGFloat = 2
        let visible = windows.filter { $0.alpha > 0 && $0.ownerPID != selfPID }
        let candidates = visible.filter { isEligibleFullScreenLayer($0.layer) && !$0.isSystemSurface && !$0.isMenuBar }
        let menuBars = visible.filter(\.isMenuBar)

        return screens.contains { screen in
            let frame = screen.frame
            let screenCG = CGRect(x: frame.minX, y: primary.frame.height - frame.maxY,
                                  width: frame.width, height: frame.height)
            let hasMenuBar = menuBars.contains { menu in
                let overlap = menu.bounds.intersection(screenCG)
                return abs(menu.bounds.minY - screenCG.minY) <= tolerance
                    && menu.bounds.height >= 12 && menu.bounds.height <= max(48, screen.safeAreaTop + tolerance)
                    && overlap.width >= screenCG.width / 4
            }
            return candidates.contains { window in
                let bounds = window.bounds
                guard bounds.minX <= screenCG.minX + tolerance, bounds.maxX >= screenCG.maxX - tolerance,
                      bounds.maxY >= screenCG.maxY - tolerance else { return false }
                let coversMenuBarLayer = window.layer >= mainMenuLayer
                if bounds.minY <= screenCG.minY + tolerance {
                    return !hasMenuBar || coversMenuBarLayer
                }
                return screen.safeAreaTop > tolerance && !hasMenuBar
                    && abs(bounds.minY - (screenCG.minY + screen.safeAreaTop)) <= tolerance
            }
        }
    }
}
