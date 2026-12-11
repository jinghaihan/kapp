import AppKit
import ApplicationServices
@preconcurrency import ScreenCaptureKit

/// WindowServer order is front to back. ScreenCaptureKit supplies the capture handles,
/// but its window array is not a stacking order.
struct WindowHitRegion: Equatable {
    let id: CGWindowID
    let frame: CGRect

    static func hit(at point: CGPoint, in regions: [Self]) -> Self? {
        regions.first { $0.frame.contains(point) }
    }

    static func appKitRect(_ rect: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenTop - rect.maxY, width: rect.width, height: rect.height)
    }

    static func currentFrame(for id: CGWindowID) -> CGRect? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        guard let item = info?.first,
              item[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = item[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }
}

enum WindowSelectionPolicy {
    static func isVisible(alpha: Double) -> Bool {
        // Some apps keep utility windows alive at alpha 0.001 instead of hiding
        // them. Their large frames must not intercept selection of visible apps.
        alpha >= 0.01
    }

    static func isApplicationWindow(layer: Int) -> Bool {
        // Include normal, floating, modal and utility windows. Exclude desktop
        // surfaces and system overlay levels without identifying their owners.
        layer >= NSWindow.Level.normal.rawValue && layer < Int(CGWindowLevelForKey(.dockWindow))
    }
}

@MainActor
enum WindowSelectionTarget {
    case window(SCWindow, screenRect: CGRect)
    /// Global AppKit coordinates. A web viewport is a fixed screen area, not the entire window.
    case area(CGRect)

    var screenRect: CGRect {
        switch self {
        case .window(_, let rect), .area(let rect): rect
        }
    }
}

@MainActor
final class WindowSelectionTargets {
    private let windows: [CGWindowID: SCWindow]
    private var regions: [WindowHitRegion] = []
    private var previousWindowID: CGWindowID?
    private var previousWindowFrame: CGRect?
    private var webArea: CGRect?
    private var lastRefresh = Date.distantPast
    private var lastAccessibilityQuery = Date.distantPast

    init(windows: [SCWindow]) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let eligible = Dictionary(uniqueKeysWithValues: windows.filter {
            $0.isOnScreen && $0.owningApplication != nil && $0.owningApplication?.processID != ownPID
                && $0.frame.width >= 24 && $0.frame.height >= 24
                && WindowSelectionPolicy.isApplicationWindow(layer: $0.windowLayer)
        }.map { ($0.windowID, $0) })
        self.windows = eligible
        refreshRegions()
    }

    private func refreshRegions() {
        lastRefresh = Date()
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        regions = info.compactMap { item in
            guard let id = item[kCGWindowNumber as String] as? CGWindowID,
                  windows[id] != nil,
                  WindowSelectionPolicy.isVisible(alpha: item[kCGWindowAlpha as String] as? Double ?? 1),
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return WindowHitRegion(id: id, frame: frame)
        }
    }

    func target(at screenPoint: CGPoint) -> WindowSelectionTarget? {
        if Date().timeIntervalSince(lastRefresh) >= 0.5 { refreshRegions() }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let point = CGPoint(x: screenPoint.x, y: top - screenPoint.y)
        guard let region = WindowHitRegion.hit(at: point, in: regions), let window = windows[region.id] else { return nil }
        // Retry when moving from a browser toolbar into its page, but bound the
        // cross-process work instead of querying accessibility on every mouse event.
        if previousWindowID != region.id || previousWindowFrame != region.frame
            || (webArea == nil && Date().timeIntervalSince(lastAccessibilityQuery) >= 0.3) {
            previousWindowID = region.id
            previousWindowFrame = region.frame
            lastAccessibilityQuery = Date()
            webArea = BrowserContentRegion.find(in: window, frame: region.frame, at: point)
        }
        let content = webArea.flatMap { $0.contains(point) ? $0 : nil }
        if let content, content != region.frame {
            return .area(WindowHitRegion.appKitRect(content, primaryScreenTop: top))
        }
        // A full-window web view still benefits from native window capture and
        // tracking. Crop only when the page really occupies a smaller rectangle.
        return .window(window, screenRect: WindowHitRegion.appKitRect(region.frame, primaryScreenTop: top))
    }
}

/// Optional native accessibility refinement. No permission prompt, AppleScript,
/// fixed browser toolbar heights, or inspection of page text is involved.
@MainActor
private enum BrowserContentRegion {
    static func find(in window: SCWindow, frame windowFrame: CGRect, at point: CGPoint) -> CGRect? {
        guard AXIsProcessTrusted(), let app = window.owningApplication,
              let url = NSRunningApplication(processIdentifier: app.processID)?.bundleURL,
              let bundle = Bundle(url: url),
              let urlTypes = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        else { return nil }
        // Discover browser capability from standard URL registrations, rather
        // than maintaining a list of supported browser bundle identifiers.
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        guard schemes.contains(where: { ["http", "https"].contains($0.lowercased()) }) else { return nil }
        let application = AXUIElementCreateApplication(app.processID)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) == .success else { return nil }
        var candidate: CGRect?
        var clip = windowFrame
        var reachedWindow = false
        let deadline = Date().addingTimeInterval(0.1)
        for _ in 0..<40 {
            guard Date() < deadline, let current = element else { break }
            let role = attribute(current, kAXRoleAttribute) as? String
            if role == "AXWebArea", let frame = frame(current) {
                candidate = frame
                clip = windowFrame
            }
            if candidate != nil, role == kAXScrollAreaRole, let frame = frame(current) { clip = clip.intersection(frame) }
            if role == kAXWindowRole {
                reachedWindow = true
                break
            }
            guard let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = (parent as! AXUIElement)
        }
        guard reachedWindow, let candidate else { return nil }
        let visible = candidate.intersection(clip)
        guard visible.width >= 24, visible.height >= 24, visible.contains(point) else { return nil }
        return visible
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }
}
