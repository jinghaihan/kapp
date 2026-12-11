//
//  SelectionBorderFrame.swift
//  BetterCapture
//
//  Created by Joshua Sattler on 13.02.26.
//

import AppKit

/// A lightweight, click-through panel that draws a dashed border around the
/// selected recording area while a recording is in progress.
@MainActor
final class SelectionBorderFrame {

    init() {}

    private var panel: NSPanel?
    private var trackingTimer: Timer?

    /// Shows the dashed border frame at the given screen-coordinate rect.
    /// - Parameter screenRect: Rectangle in NSScreen coordinates (bottom-left origin)
    func show(screenRect: CGRect, windowID: CGWindowID? = nil) {
        dismiss()

        let panel = NSPanel(
            contentRect: screenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false

        let borderView = SelectionBorderView(frame: NSRect(origin: .zero, size: screenRect.size))
        panel.contentView = borderView
        panel.orderFront(nil)

        self.panel = panel
        if let windowID {
            trackingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateFrame(for: windowID) }
            }
        }
    }

    private func updateFrame(for id: CGWindowID) {
        guard let panel else { return }
        guard let frame = WindowHitRegion.currentFrame(for: id) else {
            panel.orderOut(nil)
            return
        }
        let rect = WindowHitRegion.appKitRect(frame, primaryScreenTop: NSScreen.screens.first?.frame.maxY ?? 0)
        if panel.frame != rect { panel.setFrame(rect, display: true) }
        if !panel.isVisible { panel.orderFront(nil) }
    }

    /// Removes the border frame from screen.
    func dismiss() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

// MARK: - SelectionBorderView

/// Draws only a dashed rectangular border, nothing else.
final class SelectionBorderView: NSView {

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Self.drawBorder(in: context, bounds: bounds)
    }

    static func drawBorder(in context: CGContext, bounds: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        // Keep both strokes inside the capture bounds, including at display edges.
        let borderRect = bounds.insetBy(dx: 2, dy: 2)

        // Black outline underneath for contrast on light backgrounds
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        context.setLineWidth(2)
        context.stroke(borderRect)

        // White dashed stroke on top
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [6, 4])
        context.stroke(borderRect)
    }
}
