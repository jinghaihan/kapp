import AppKit
import Testing
import ScreenCaptureKit
@testable import Kapp

@MainActor
struct SelectionModeTests {
    @Test func clickingAPreviewLocksTheContentAreaAndMouseMovementDoesNotReselect() throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        let observer = SelectionObserver()
        view.delegate = observer
        let rect = CGRect(x: screen.frame.minX + 40, y: screen.frame.minY + 70, width: 450, height: 280)
        view.targetAtPoint = { _ in .area(rect) }
        view.previewWindow(at: CGPoint(x: rect.midX, y: rect.midY))
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: CGPoint(x: 100, y: 100)))
        // Normal mouse jitter must not turn a click into a manual crop.
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: CGPoint(x: 102, y: 101)))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: CGPoint(x: 102, y: 101)))
        view.targetAtPoint = { _ in .area(CGRect(x: 0, y: 0, width: 50, height: 50)) }
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: CGPoint(x: 300, y: 300)))
        confirm(view)
        #expect(observer.rect == rect)
        #expect(view.selectedWindow == nil, "A web content area must not capture the entire browser window.")
    }

    @Test func draggingOverridesTheAutomaticallyDetectedArea() throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        let observer = SelectionObserver()
        view.delegate = observer
        view.targetAtPoint = { _ in .area(screen.frame) }
        draw(view, from: CGPoint(x: 100, y: 80), to: CGPoint(x: 400, y: 250))
        confirm(view)
        #expect(observer.rect == CGRect(x: screen.frame.minX + 100, y: screen.frame.minY + 80,
                                       width: 300, height: 170))
    }

    @Test func clickingOutsideALockedAreaSelectsAnotherTarget() throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        let observer = SelectionObserver()
        view.delegate = observer
        draw(view, from: CGPoint(x: 30, y: 40), to: CGPoint(x: 200, y: 180))
        let rect = CGRect(x: screen.frame.minX + 300, y: screen.frame.minY + 50, width: 250, height: 300)
        view.targetAtPoint = { _ in .area(rect) }
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: CGPoint(x: 450, y: 200)))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: CGPoint(x: 450, y: 200)))
        confirm(view)
        #expect(observer.rect == rect)
    }

    @Test func exitingFullScreenRestoresThePreviousArea() throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        let delegate = SelectionObserver()
        view.delegate = delegate
        draw(view, from: CGPoint(x: 50, y: 60), to: CGPoint(x: 220, y: 180))
        #expect(try drawsSelectionOverlay(view))
        view.selectFullScreen()
        #expect(try !drawsSelectionOverlay(view))
        confirm(view)
        #expect(delegate.rect?.size == CGSize(width: 600, height: 400))
        view.showDimensions() // Kap ignores the crop control while fullscreen is selected.
        confirm(view)
        #expect(delegate.rect?.size == CGSize(width: 600, height: 400))
        view.selectFullScreen()
        #expect(try drawsSelectionOverlay(view))
        confirm(view)
        #expect(delegate.rect == CGRect(x: screen.frame.minX + 50, y: screen.frame.minY + 60,
                                        width: 170, height: 120))
    }

    @Test func fullScreenCanReturnToAnEmptyCanvasAndDrawAgain() throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        let delegate = SelectionObserver()
        view.delegate = delegate
        view.selectFullScreen()
        view.selectFullScreen()
        confirm(view)
        #expect(delegate.rect == nil)
        draw(view, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 350, y: 250))
        confirm(view)
        #expect(delegate.rect?.size == CGSize(width: 250, height: 150))
    }

    @Test(arguments: [1, 2])
    func fullScreenSelectionShowsEveryBorderWithoutDimming(scale: Int) throws {
        let screen = try #require(NSScreen.main)
        let view = AreaSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     screen: screen, model: RecorderModel())
        view.selectFullScreen()
        let bitmap = try render(view, scale: scale)
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        let band = 4 * scale
        let edges = [
            (0..<width, 0..<band),
            (0..<width, (height - band)..<height),
            (0..<band, 0..<height),
            ((width - band)..<width, 0..<height)
        ]
        for (columns, rows) in edges {
            #expect(rows.contains { y in
                columns.contains { x in
                    (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.4
                }
            }, "Selecting full screen must show a border on every edge before recording starts.")
        }
        #expect(bitmap.colorAt(x: width / 2, y: height / 2)?.alphaComponent == 0)
    }

    private func render(_ view: AreaSelectionView, scale: Int = 1) throws -> NSBitmapImageRep {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * scale,
            pixelsHigh: Int(view.bounds.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        view.draw(view.bounds)
        return bitmap
    }

    private func drawsSelectionOverlay(_ view: AreaSelectionView) throws -> Bool {
        let bitmap = try render(view)
        return (0..<bitmap.pixelsHigh).contains { row in
            (bitmap.colorAt(x: 0, y: row)?.alphaComponent ?? 0) > 0
        }
    }

    private func draw(_ view: AreaSelectionView, from start: CGPoint, to end: CGPoint) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                           windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private func confirm(_ view: AreaSelectionView) {
        view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
    }
}

@MainActor
private final class SelectionObserver: AreaSelectionViewDelegate {
    var rect: CGRect?
    func areaSelectionView(_ view: AreaSelectionView, didConfirmSelection rect: CGRect, on screen: NSScreen) { self.rect = rect }
    func areaSelectionViewDidCancel(_ view: AreaSelectionView) {}
    func areaSelectionViewDidBeginDrawing(_ view: AreaSelectionView) {}
    func areaSelectionView(_ view: AreaSelectionView, didSelectWindow window: SCWindow) {}
}
