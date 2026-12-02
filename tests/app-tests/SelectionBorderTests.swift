import AppKit
import Testing
@testable import Kapp

@MainActor
struct SelectionBorderTests {
    @Test(arguments: [1, 2])
    func recordingBorderIsVisibleInsideEveryEdge(scale: Int) throws {
        let width = 160
        let height = 100
        let view = SelectionBorderView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(x: 0, y: 0, width: width * scale, height: height * scale))
        context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        view.draw(view.bounds)

        let pixelWidth = bitmap.pixelsWide
        let pixelHeight = bitmap.pixelsHigh
        let band = 4 * scale
        let edges = [
            (0..<pixelWidth, 0..<band),
            (0..<pixelWidth, (pixelHeight - band)..<pixelHeight),
            (0..<band, 0..<pixelHeight),
            ((pixelWidth - band)..<pixelWidth, 0..<pixelHeight)
        ]
        for (columns, rows) in edges {
            var hasLightDash = false
            var hasDarkOutline = false
            for y in rows {
                for x in columns {
                    guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.4 else { continue }
                    hasLightDash = hasLightDash || color.redComponent > 0.9
                    hasDarkOutline = hasDarkOutline || color.redComponent < 0.1
                }
            }
            #expect(hasLightDash, "Each screen edge must show white dashes.")
            #expect(hasDarkOutline, "Each screen edge must retain contrast on light backgrounds.")
        }
        for y in band..<(pixelHeight - band) {
            for x in band..<(pixelWidth - band) {
                #expect(bitmap.colorAt(x: x, y: y)?.alphaComponent == 0,
                        "The recording indicator must not shade the captured area.")
            }
        }
    }
}
