import CoreGraphics
import Testing
@testable import Kapp

struct WindowSelectionTests {
    @Test func nearlyInvisibleUtilityWindowDoesNotInterceptThePointer() {
        // Actual bounds and opacity of a retained CodexBar window, positioned
        // partly above the secondary display in front of the browser.
        let helper = WindowHitRegion(id: 1, frame: CGRect(x: 1439, y: -155, width: 1200, height: 1055))
        let browser = WindowHitRegion(id: 2, frame: CGRect(x: 1440, y: 88, width: 1920, height: 992))
        let windows: [(WindowHitRegion, Double)] = [(helper, 0.001000000047497451), (browser, 1)]
        let visible = windows.filter { WindowSelectionPolicy.isVisible(alpha: $0.1) }.map(\.0)
        #expect(WindowHitRegion.hit(at: CGPoint(x: 2000, y: 500), in: visible) == browser)
    }

    @Test func visibleTranslucentWindowsRemainSelectable() {
        #expect(WindowSelectionPolicy.isVisible(alpha: 0.5))
        #expect(WindowSelectionPolicy.isVisible(alpha: 1))
        #expect(!WindowSelectionPolicy.isVisible(alpha: 0))
        #expect(!WindowSelectionPolicy.isVisible(alpha: .nan))
    }

    @Test func transparentFullScreenDockSurfaceDoesNotHideChatGPT() {
        let windows: [(Int, WindowHitRegion)] = [
            (20, WindowHitRegion(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))),
            (0, WindowHitRegion(id: 2, frame: CGRect(x: 104, y: 52, width: 1132, height: 787)))
        ]
        let eligible = windows.filter {
            WindowSelectionPolicy.isApplicationWindow(layer: $0.0)
        }.map(\.1)
        #expect(WindowHitRegion.hit(at: CGPoint(x: 630, y: 560), in: eligible)?.id == 2)
    }

    @Test func floatingAppWindowsRemainSelectableButMenuBarHelpersDoNot() {
        #expect(WindowSelectionPolicy.isApplicationWindow(layer: 0))
        #expect(WindowSelectionPolicy.isApplicationWindow(layer: 3))
        #expect(WindowSelectionPolicy.isApplicationWindow(layer: 8))
        #expect(WindowSelectionPolicy.isApplicationWindow(layer: 19))
        #expect(!WindowSelectionPolicy.isApplicationWindow(layer: 20))
        #expect(!WindowSelectionPolicy.isApplicationWindow(layer: 25))
        #expect(!WindowSelectionPolicy.isApplicationWindow(layer: -1))
    }

    @Test func overlapUsesStackingOrderRatherThanWindowSize() {
        let front = WindowHitRegion(id: 12, frame: CGRect(x: 100, y: 100, width: 800, height: 600))
        let behind = WindowHitRegion(id: 3, frame: CGRect(x: 200, y: 200, width: 300, height: 200))
        #expect(WindowHitRegion.hit(at: CGPoint(x: 250, y: 250), in: [front, behind])?.id == 12)
        #expect(WindowHitRegion.hit(at: CGPoint(x: 250, y: 250), in: [behind, front])?.id == 3)
        #expect(WindowHitRegion.hit(at: CGPoint(x: 950, y: 250), in: [front, behind]) == nil)
    }

    @Test func separateBrowserToolbarDoesNotBecomePartOfTheContentWindow() {
        let toolbar = WindowHitRegion(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 85))
        let page = WindowHitRegion(id: 2, frame: CGRect(x: 0, y: 85, width: 1440, height: 815))
        #expect(WindowHitRegion.hit(at: CGPoint(x: 500, y: 100), in: [toolbar, page]) == page)
        #expect(WindowHitRegion.hit(at: CGPoint(x: 500, y: 30), in: [toolbar, page]) == toolbar)
    }

    @Test func convertsDisplaysAboveAndLeftOfThePrimaryWithoutUsingPixelScale() {
        let quartz = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)
        #expect(WindowHitRegion.appKitRect(quartz, primaryScreenTop: 900)
            == CGRect(x: -1920, y: 900, width: 1920, height: 1080))
        let crossing = CGRect(x: -100, y: 100, width: 600, height: 400)
        #expect(WindowHitRegion.appKitRect(crossing, primaryScreenTop: 900)
            == CGRect(x: -100, y: 400, width: 600, height: 400))
    }
}
