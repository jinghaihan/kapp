import AVFoundation
import AppKit
import Testing
@testable import Kapp

@MainActor
struct TrimRangeTests {
    @Test func sizeFieldsPreserveOddValuesLikeKap() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = EditorModel(source: try await RecordingFixture.make(in: directory))
        defer { model.close() }
        await model.load(autoPlay: false)
        model.setWidth(33)
        #expect(model.outputWidth == 33 && model.outputHeight == 25)
        model.setHeight(17)
        #expect(model.outputWidth == 22 && model.outputHeight == 17)
    }

    @Test func trackClicksSeekWithinTheSelectedRangeWithoutStartingPlayback() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = EditorModel(source: try await RecordingFixture.make(in: directory))
        defer { model.close() }
        await model.load(autoPlay: false)
        model.updateTrim(start: 0.2)
        model.updateTrim(end: 0.7)
        let control = TrimRangeControl(frame: CGRect(x: 0, y: 0, width: 400, height: 32))
        control.model = model
        control.duration = model.fullDuration
        control.range = model.range
        let position = TrimGeometry.position(for: 0.45, duration: model.fullDuration, width: 400)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: position, y: 16),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { control.mouseDown(with: event) }
            else { control.mouseUp(with: event) }
        }
        #expect(abs(model.currentTime - 0.45) < 0.001)
        #expect(!model.isPlaying)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 300, y: 16),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { control.mouseDown(with: event) }
            else { control.mouseUp(with: event) }
        }
        #expect(abs(model.currentTime - 0.45) < 0.001, "Clicking outside the selected segment must not remap into it.")
    }

    @Test func endpointsImmediatelyUpdateTheExportAndPlaybackBounds() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await RecordingFixture.make(in: directory)
        let model = EditorModel(source: source)
        defer { model.close() }
        await model.load(autoPlay: false)
        model.beginDragging()
        model.updateTrim(start: 0.5)
        model.updateTrim(end: 1.5)
        model.endDragging()
        #expect(model.isPlaying, "Kap resumes playback when a trim handle is released.")
        let range = try #require(model.range)
        #expect(range.start == 0.5 && range.end == 1.5)
        #expect(model.canExport)
        #expect(model.player.currentItem?.reversePlaybackEndTime.seconds == 0.5)
        #expect(model.player.currentItem?.forwardPlaybackEndTime.seconds == 1.5)
        model.updateTrim(start: 10)
        #expect(try #require(model.range).start < 1.5)
        model.updateTrim(end: -1)
        let clamped = try #require(model.range)
        #expect(clamped.end > clamped.start)
    }

    @Test func geometryMapsBothEndpointsWithoutClippingTheHandles() {
        #expect(TrimGeometry.position(for: 0, duration: 10, width: 400) == 2.5)
        #expect(TrimGeometry.position(for: 10, duration: 10, width: 400) == 397.5)
        #expect(TrimGeometry.time(at: -20, duration: 10, width: 400) == 0)
        #expect(TrimGeometry.time(at: 500, duration: 10, width: 400) == 10)
        for time in [0.0, 0.5, 2, 7.3, 10] {
            let position = TrimGeometry.position(for: time, duration: 10, width: 400)
            #expect(abs(TrimGeometry.time(at: position, duration: 10, width: 400) - time) < 0.000001)
        }
    }

    @Test func releasingTheLeftHandlePlaysFromTheNewStartAndLoopsWithinTheTrim() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = EditorModel(source: try await RecordingFixture.make(in: directory))
        defer { model.close() }
        await model.load(autoPlay: false)
        model.beginDragging()
        for start in [0.3, 0.7, 1.0, 1.2] { model.updateTrim(start: start) }
        model.updateTrim(end: 1.8)
        model.updateTrim(start: 1.2)
        model.endDragging()
        for _ in 0..<150 {
            if model.player.rate > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.player.rate > 0)
        #expect(model.player.currentTime().seconds >= 1.2 - 1.0 / 600)
        for _ in 0..<45 {
            try await Task.sleep(for: .milliseconds(20))
            let time = model.player.currentTime().seconds
            #expect(time >= 1.2 - 1.0 / 600 && time <= 1.8 + 1.0 / 30, "Actual AVPlayer playback must stay inside the trim, including after looping.")
        }
    }

    @Test func thumbnailUsesTheOriginalTimelineAndShowsTheRequestedFrame() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = EditorModel(source: try await RecordingFixture.make(in: directory))
        defer { model.close() }
        await model.load(autoPlay: false)
        model.updateTrim(start: 1.2)
        model.updateTrim(end: 1.8)
        model.showThumbnail(at: 0.25)
        #expect(abs(try #require(model.hoverTime) - 0.5) < 0.001)
        for _ in 0..<150 {
            if model.thumbnail != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let image = try #require(model.thumbnail)
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        #expect(color.redComponent > 0.8 && color.blueComponent < 0.2, "Hovering at 0.5 seconds must show the red first half, even when the trim only contains blue frames.")
    }

    @Test func renderedProgressStartsAtTheTrimHandle() throws {
        let control = TrimRangeControl(frame: CGRect(x: 0, y: 0, width: 400, height: 32))
        control.duration = 10
        control.range = try ClipRange(start: 2, end: 8)
        control.time = 5
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        control.draw(control.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let before = try #require(bitmap.colorAt(x: 40, y: 16))
        let played = try #require(bitmap.colorAt(x: 120, y: 16))
        let remaining = try #require(bitmap.colorAt(x: 280, y: 16))
        #expect(before.alphaComponent < 0.3, "The discarded beginning must not contain playback progress.")
        #expect(played.alphaComponent > 0.9)
        #expect(remaining.alphaComponent > before.alphaComponent && remaining.alphaComponent < played.alphaComponent)
    }
}
