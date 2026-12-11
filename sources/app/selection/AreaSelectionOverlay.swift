//
//  AreaSelectionOverlay.swift
//  BetterCapture
//
//  Created by Joshua Sattler on 11.02.26.
//

import AppKit
import OSLog
import SwiftUI
@preconcurrency import ScreenCaptureKit

/// Result of an area selection operation
@MainActor
struct AreaSelectionResult {
    /// The selected rectangle in screen points (NSScreen coordinate space, origin bottom-left)
    let screenRect: CGRect
    /// The NSScreen on which the selection was made
    let screen: NSScreen
    var window: SCWindow? = nil
}

// MARK: - AreaSelectionPanel

/// A borderless, transparent panel that covers a display for rectangle drawing
final class AreaSelectionPanel: NSPanel {

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - AreaSelectionOverlay

/// Manages the area selection overlay for drawing a capture rectangle on screen
@MainActor
final class AreaSelectionOverlay {

    init() {}

    // MARK: - Properties

    private var panels: [AreaSelectionPanel] = []
    private var overlayViews: [AreaSelectionView] = []
    private var continuation: CheckedContinuation<AreaSelectionResult?, Never>?
    private var presentationID = UUID()
    private var previewTimer: Timer?

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Kapp",
        category: "AreaSelectionOverlay"
    )

    // MARK: - Public Methods

    /// Presents the area selection overlay on all connected displays
    /// - Returns: The selected area result, or nil if cancelled
    func present(model: RecorderModel, showWindowMenu: Bool = false) async -> AreaSelectionResult? {
        let requestID = UUID()
        presentationID = requestID
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            logger.error("No screens available")
            return nil
        }

        logger.info("Presenting area selection on \(screens.count) screen(s)")

        let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard presentationID == requestID, !Task.isCancelled else { return nil }
        let targets = WindowSelectionTargets(windows: content?.windows ?? [])

        return await withCheckedContinuation { continuation in
            self.continuation = continuation

            for screen in screens {
                let panel = AreaSelectionPanel(screen: screen)

                let overlayView = AreaSelectionView(
                    frame: NSRect(origin: .zero, size: screen.frame.size),
                    screen: screen,
                    model: model
                )
                overlayView.delegate = self
                overlayView.targetAtPoint = { targets.target(at: $0) }
                overlayView.canPreviewWindow = { [weak self] in
                    self?.overlayViews.allSatisfy { $0.isAwaitingSelection } ?? false
                }

                panel.contentView = overlayView
                panel.orderFront(nil)
                if screen.frame.contains(NSEvent.mouseLocation) { overlayView.showInitialControls() }

                panels.append(panel)
                overlayViews.append(overlayView)
            }

            // Ensure the panels capture all events
            let active = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            active?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            (active?.contentView as? AreaSelectionView)?.previewWindow(at: NSEvent.mouseLocation)
            previewTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for view in self.overlayViews { view.previewWindow(at: NSEvent.mouseLocation) }
                }
            }
            if showWindowMenu, let view = active?.contentView as? AreaSelectionView {
                Task { await view.showWindowMenu() }
            }
        }
    }

    func cancel() {
        presentationID = UUID()
        dismiss()
        continuation?.resume(returning: nil)
        continuation = nil
    }

    // MARK: - Private Methods

    private func dismiss() {
        previewTimer?.invalidate()
        previewTimer = nil
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        overlayViews.removeAll()
        NSCursor.arrow.set()
    }

    /// Clears the selection on all overlay views except the given one
    private func clearOtherViews(except activeView: AreaSelectionView) {
        for view in overlayViews where view !== activeView {
            view.resetSelection()
        }
    }
}

// MARK: - AreaSelectionViewDelegate

extension AreaSelectionOverlay: AreaSelectionViewDelegate {

    func areaSelectionView(_ view: AreaSelectionView, didConfirmSelection rect: CGRect, on screen: NSScreen) {
        logger.info("Area selected: \(rect.origin.x),\(rect.origin.y) \(rect.width)x\(rect.height)")

        let result = AreaSelectionResult(screenRect: rect, screen: screen, window: view.selectedWindow)
        dismiss()
        continuation?.resume(returning: result)
        continuation = nil
    }

    func areaSelectionViewDidCancel(_ view: AreaSelectionView) {
        logger.info("Area selection cancelled")
        dismiss()
        continuation?.resume(returning: nil)
        continuation = nil
    }

    func areaSelectionViewDidBeginDrawing(_ view: AreaSelectionView) {
        clearOtherViews(except: view)
    }

    func areaSelectionView(_ view: AreaSelectionView, didSelectWindow window: SCWindow) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let rect = CGRect(x: window.frame.minX, y: top - window.frame.maxY,
                          width: window.frame.width, height: window.frame.height)
        let target = overlayViews.max {
            let left = ($0.window?.frame ?? .zero).intersection(rect)
            let right = ($1.window?.frame ?? .zero).intersection(rect)
            return left.width * left.height < right.width * right.height
        } ?? view
        clearOtherViews(except: target)
        target.selectWindow(window, screenRect: rect)
        target.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - AreaSelectionViewDelegate Protocol

@MainActor
protocol AreaSelectionViewDelegate: AnyObject {
    func areaSelectionView(_ view: AreaSelectionView, didConfirmSelection rect: CGRect, on screen: NSScreen)
    func areaSelectionViewDidCancel(_ view: AreaSelectionView)
    func areaSelectionViewDidBeginDrawing(_ view: AreaSelectionView)
    func areaSelectionView(_ view: AreaSelectionView, didSelectWindow window: SCWindow)
}

// MARK: - Interaction State

private enum InteractionState {
    case idle
    case pointing(origin: CGPoint, target: WindowSelectionTarget?)
    case drawing(origin: CGPoint)
    case adjusting
    case moving(offset: CGPoint)
    case resizing(handle: ResizeHandle)
}

private enum ResizeHandle {
    case topLeft, top, topRight
    case left, right
    case bottomLeft, bottom, bottomRight
}

// MARK: - AreaSelectionView

/// The NSView that handles drawing the overlay, selection rectangle, and user interaction
@MainActor
final class AreaSelectionView: NSView {

    // MARK: - Properties

    weak var delegate: AreaSelectionViewDelegate?

    private let screen: NSScreen
    private let model: RecorderModel
    private let controls = SelectionControls()
    private var selectionRect: CGRect = .zero
    private var areaBeforeFullScreen: CGRect = .zero
    private(set) var selectedWindow: SCWindow?
    private var interactionState: InteractionState = .idle
    private var trackingArea: NSTrackingArea?
    var targetAtPoint: ((CGPoint) -> WindowSelectionTarget?)?
    var canPreviewWindow: (() -> Bool)?
    private var hoveredTarget: WindowSelectionTarget?
    var isAwaitingSelection: Bool {
        if case .idle = interactionState { return true }
        return false
    }

    /// Whether the dimmed overlay should be shown (only after user starts drawing)
    private var showOverlay = false

    /// Minimum selection size in points
    private let minimumSize: CGFloat = 24

    /// Size of resize handles in points
    private let handleSize: CGFloat = 8

    /// Margin around handles for hit testing
    private let handleHitMargin: CGFloat = 8

    /// Overlay dimming opacity
    private let dimmingOpacity: CGFloat = 0.5

    /// Confirm and cancel buttons shown during adjusting state
    private var buttonContainer: NSView?

    /// Position of the button container, updated as the selection moves
    private var buttonContainerCenterX: NSLayoutConstraint?
    private var buttonContainerCenterY: NSLayoutConstraint?

    // MARK: - Initialization

    init(frame: NSRect, screen: NSScreen, model: RecorderModel) {
        self.screen = screen
        self.model = model
        super.init(frame: frame)
        setupTrackingArea()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Public Methods

    func showInitialControls() { showActionButtons() }

    /// Resets the selection, called by the overlay coordinator to clear other screens
    func resetSelection() {
        selectionRect = .zero
        areaBeforeFullScreen = .zero
        controls.isFullScreen = false
        selectedWindow = nil
        hoveredTarget = nil
        interactionState = .idle
        showOverlay = false
        hideActionButtons()
        needsDisplay = true
    }

    // MARK: - View Lifecycle

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        setupTrackingArea()
    }

    private func setupTrackingArea() {
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Key Events

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Escape
            delegate?.areaSelectionViewDidCancel(self)
        case 36, 76: // Enter / Return
            confirmSelectionIfValid()
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        // Ensure this panel becomes key so keyboard events route here
        window?.makeKey()

        let point = convert(event.locationInWindow, from: nil)
        guard !controls.isFullScreen else { return }

        // Double-click inside selection to confirm
        if event.clickCount == 2, case .adjusting = interactionState, selectionRect.contains(point) {
            confirmSelectionIfValid()
            return
        }
        selectedWindow = nil

        switch interactionState {
        case .adjusting:
            // Check if clicking on a resize handle first (highest priority)
            if let handle = resizeHandle(at: point) {
                hideActionButtons()
                interactionState = .resizing(handle: handle)
            }
            // Check if clicking inside the selection (to move it)
            else if selectionRect.contains(point) {
                hideActionButtons()
                let offset = CGPoint(
                    x: point.x - selectionRect.origin.x,
                    y: point.y - selectionRect.origin.y
                )
                interactionState = .moving(offset: offset)
            }
            // Clicking outside the selection starts a new one
            else {
                hideActionButtons()
                beginPointing(at: point)
            }

        case .idle:
            beginPointing(at: point)

        default:
            break
        }

        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clampedPoint = clampToView(point)

        switch interactionState {
        case .pointing(let origin, _):
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return }
            hideActionButtons()
            hoveredTarget = nil
            beginDrawing(at: origin)
            selectionRect = rectFrom(origin, to: clampedPoint)

        case .drawing(let origin):
            selectionRect = rectFrom(origin, to: clampedPoint)

        case .moving(let offset):
            var newOrigin = CGPoint(
                x: clampedPoint.x - offset.x,
                y: clampedPoint.y - offset.y
            )
            // Clamp to view bounds
            newOrigin.x = max(0, min(newOrigin.x, bounds.width - selectionRect.width))
            newOrigin.y = max(0, min(newOrigin.y, bounds.height - selectionRect.height))
            selectionRect.origin = newOrigin

        case .resizing(let handle):
            applyResize(handle: handle, to: clampedPoint)

        default:
            break
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        switch interactionState {
        case .pointing(_, let target):
            if let target {
                lockTarget(target)
            } else {
                interactionState = .idle
            }

        case .drawing:
            if selectionRect.width >= minimumSize && selectionRect.height >= minimumSize {
                interactionState = .adjusting
                showActionButtons()
            } else {
                // Selection too small, reset
                selectionRect = .zero
                interactionState = .idle
                showOverlay = false
            }

        case .moving:
            interactionState = .adjusting
            showActionButtons()

        case .resizing:
            enforceMinimumSize()
            interactionState = .adjusting
            showActionButtons()

        default:
            break
        }

        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        previewWindow(at: CGPoint(x: point.x + screen.frame.minX, y: point.y + screen.frame.minY))
        updateCursor(at: point)
    }

    func previewWindow(at screenPoint: CGPoint) {
        guard isAwaitingSelection, canPreviewWindow?() ?? true else { return }
        guard screen.frame.contains(screenPoint) else {
            hoveredTarget = nil
            selectionRect = .zero
            showOverlay = false
            needsDisplay = true
            return
        }
        if let container = buttonContainer,
           container.frame.contains(CGPoint(x: screenPoint.x - screen.frame.minX, y: screenPoint.y - screen.frame.minY)) { return }
        hoveredTarget = targetAtPoint?(screenPoint)
        selectionRect = hoveredTarget?.screenRect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds) ?? .zero
        showOverlay = hoveredTarget != nil
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard isAwaitingSelection else { return }
        hoveredTarget = nil
        selectionRect = .zero
        showOverlay = false
        needsDisplay = true
    }

    private func lockTarget(_ target: WindowSelectionTarget) {
        delegate?.areaSelectionViewDidBeginDrawing(self)
        switch target {
        case .area(let rect):
            selectedWindow = nil
            selectionRect = rect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds)
            interactionState = .adjusting
            showOverlay = true
            showActionButtons()
        case .window(let window, let rect):
            selectWindow(window, screenRect: rect)
        }
        hoveredTarget = nil
    }

    private func beginPointing(at point: CGPoint) {
        let global = CGPoint(x: point.x + screen.frame.minX, y: point.y + screen.frame.minY)
        let target = targetAtPoint?(global)
        hoveredTarget = nil
        selectionRect = target?.screenRect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds) ?? .zero
        showOverlay = target != nil
        interactionState = .pointing(origin: point, target: target)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if controls.isFullScreen {
            SelectionBorderView.drawBorder(in: context, bounds: bounds)
            return
        }

        // Only draw the dimmed overlay after the user starts drawing
        guard showOverlay else { return }

        // Draw dimmed overlay
        context.setFillColor(NSColor.black.withAlphaComponent(dimmingOpacity).cgColor)
        context.fill(bounds)

        guard selectionRect.width > 0 && selectionRect.height > 0 else { return }

        // Clear the selection area (make it transparent to show the screen content)
        context.setBlendMode(.clear)
        context.fill(selectionRect)
        context.setBlendMode(.normal)

        // Draw dashed selection border
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [6, 4])
        context.stroke(selectionRect)

        // Reset dash pattern for other drawing
        context.setLineDash(phase: 0, lengths: [])

        // Draw resize handles if adjusting
        if case .adjusting = interactionState, !controls.isFullScreen {
            drawResizeHandles(in: context)
            drawDimensionLabel(in: context)
        }

        // Draw dimension label while drawing
        if case .drawing = interactionState {
            drawDimensionLabel(in: context)
        }
    }

    private func drawResizeHandles(in context: CGContext) {
        let handles = allHandleRects()
        context.setFillColor(NSColor.white.cgColor)
        context.setStrokeColor(NSColor.gray.withAlphaComponent(0.5).cgColor)
        context.setLineWidth(0.5)

        for rect in handles.values {
            let path = CGPath(ellipseIn: rect, transform: nil)
            context.addPath(path)
            context.drawPath(using: .fillStroke)
        }
    }

    private func drawDimensionLabel(in context: CGContext) {
        let scale = screen.backingScaleFactor
        let pixelWidth = selectionRect.width * scale
        let pixelHeight = selectionRect.height * scale

        // Snap to even pixel counts (matches the formula used by RecorderViewModel)
        let evenWidth = Int(ceil(pixelWidth / 2) * 2)
        let evenHeight = Int(ceil(pixelHeight / 2) * 2)

        let text = "\(evenWidth) x \(evenHeight)"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let attributedString = NSAttributedString(string: text, attributes: attributes)
        let size = attributedString.size()

        let padding: CGFloat = 6
        let backgroundRect = CGRect(
            x: selectionRect.midX - (size.width + padding * 2) / 2,
            y: selectionRect.minY - size.height - padding * 2 - 8,
            width: size.width + padding * 2,
            height: size.height + padding * 2
        )

        // Ensure label stays within view bounds
        var adjustedRect = backgroundRect
        if adjustedRect.minY < 0 {
            adjustedRect.origin.y = selectionRect.maxY + 8
        }
        adjustedRect.origin.x = max(4, min(adjustedRect.origin.x, bounds.width - adjustedRect.width - 4))

        // Draw background
        context.setFillColor(NSColor.black.withAlphaComponent(0.7).cgColor)
        let bgPath = CGPath(roundedRect: adjustedRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        context.addPath(bgPath)
        context.fillPath()

        // Draw text
        let textPoint = CGPoint(
            x: adjustedRect.origin.x + padding,
            y: adjustedRect.origin.y + padding
        )
        attributedString.draw(at: textPoint)
    }

    // MARK: - Action Buttons

    private func showActionButtons() {
        controls.width = Int((selectionRect.width * screen.backingScaleFactor).rounded())
        controls.height = Int((selectionRect.height * screen.backingScaleFactor).rounded())
        guard buttonContainer == nil else {
            updateButtonPositions()
            return
        }

        let container = NSHostingView(rootView: CaptureToolbar(
            model: model,
            controls: controls,
            record: { [weak self] in self?.confirmSelectionIfValid() },
            cancel: { [weak self] in
                guard let self else { return }
                self.delegate?.areaSelectionViewDidCancel(self)
            },
            pickWindow: { [weak self] in
                Task { await self?.showWindowMenu() }
            },
            fullScreen: { [weak self] in self?.selectFullScreen() },
            dimensions: { [weak self] in self?.showDimensions() },
            resize: { [weak self] width, height in self?.resizeSelection(width: width, height: height) }
        ))
        container.clipsToBounds = false
        addSubview(container)
        container.translatesAutoresizingMaskIntoConstraints = false
        let centerX = container.centerXAnchor.constraint(equalTo: leftAnchor)
        let centerY = container.centerYAnchor.constraint(equalTo: bottomAnchor)
        NSLayoutConstraint.activate([centerX, centerY])
        buttonContainer = container
        buttonContainerCenterX = centerX
        buttonContainerCenterY = centerY
        updateButtonPositions()
    }

    private func hideActionButtons() {
        buttonContainer?.removeFromSuperview()
        buttonContainer = nil
        buttonContainerCenterX = nil
        buttonContainerCenterY = nil
    }

    private func updateButtonPositions() {
        // Kap places the action bar at 80% of the screen's height in top-left coordinates.
        buttonContainerCenterX?.constant = bounds.midX
        buttonContainerCenterY?.constant = -max(40, bounds.height * 0.2)
    }

    func selectFullScreen() {
        if controls.isFullScreen {
            returnToAreaSelection()
            return
        }
        areaBeforeFullScreen = selectionRect
        selectedWindow = nil
        controls.isFullScreen = true
        delegate?.areaSelectionViewDidBeginDrawing(self)
        selectionRect = bounds
        interactionState = .adjusting
        showOverlay = false
        showActionButtons()
        needsDisplay = true
    }

    func returnToAreaSelection() {
        controls.isFullScreen = false
        controls.advanced = false
        selectionRect = areaBeforeFullScreen
        interactionState = selectionRect.isEmpty ? .idle : .adjusting
        showOverlay = !selectionRect.isEmpty
        showActionButtons()
        needsDisplay = true
    }

    func showDimensions() {
        guard !controls.isFullScreen else { return }
        controls.advanced = true
        let pixels = Int((bounds.width * 0.2 * screen.backingScaleFactor).rounded())
        resizeSelection(width: pixels, height: Int((Double(pixels) * 0.75).rounded()))
    }

    func showWindowMenu() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let buttonContainer else { return }
            WindowSelectionMenu.present(windows: content.windows, selected: selectedWindow, in: buttonContainer) { [weak self] window in
                guard let self else { return }
                self.delegate?.areaSelectionView(self, didSelectWindow: window)
            }
        } catch {
            delegate?.areaSelectionViewDidCancel(self)
            model.onError?(error)
        }
    }

    func selectWindow(_ window: SCWindow, screenRect: CGRect) {
        selectedWindow = window
        controls.isFullScreen = false
        controls.advanced = false
        selectionRect = screenRect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds)
        interactionState = .adjusting
        showOverlay = true
        showActionButtons()
        needsDisplay = true
    }

    private func resizeSelection(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        controls.isFullScreen = false
        selectedWindow = nil
        let scale = screen.backingScaleFactor
        var size = CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        if controls.ratioLocked, !selectionRect.isEmpty {
            let ratio = selectionRect.width / selectionRect.height
            if width != Int((selectionRect.width * scale).rounded()), height == Int((selectionRect.height * scale).rounded()) {
                size.height = size.width / ratio
            } else if height != Int((selectionRect.height * scale).rounded()), width == Int((selectionRect.width * scale).rounded()) {
                size.width = size.height * ratio
            }
        }
        size.width = min(bounds.width, max(minimumSize, size.width))
        size.height = min(bounds.height, max(minimumSize, size.height))
        let center = selectionRect.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: selectionRect.midX, y: selectionRect.midY)
        delegate?.areaSelectionViewDidBeginDrawing(self)
        selectionRect = CGRect(x: max(0, min(center.x - size.width / 2, bounds.width - size.width)),
                               y: max(0, min(center.y - size.height / 2, bounds.height - size.height)),
                               width: size.width, height: size.height)
        interactionState = .adjusting
        showOverlay = true
        showActionButtons()
        needsDisplay = true
    }

    // MARK: - Handle Calculation

    private func allHandleRects() -> [ResizeHandle: CGRect] {
        let rect = selectionRect
        let size = handleSize
        let half = size / 2

        return [
            .topLeft: CGRect(x: rect.minX - half, y: rect.maxY - half, width: size, height: size),
            .top: CGRect(x: rect.midX - half, y: rect.maxY - half, width: size, height: size),
            .topRight: CGRect(x: rect.maxX - half, y: rect.maxY - half, width: size, height: size),
            .left: CGRect(x: rect.minX - half, y: rect.midY - half, width: size, height: size),
            .right: CGRect(x: rect.maxX - half, y: rect.midY - half, width: size, height: size),
            .bottomLeft: CGRect(x: rect.minX - half, y: rect.minY - half, width: size, height: size),
            .bottom: CGRect(x: rect.midX - half, y: rect.minY - half, width: size, height: size),
            .bottomRight: CGRect(x: rect.maxX - half, y: rect.minY - half, width: size, height: size)
        ]
    }

    /// Hit-tests resize handles with priority for corners over edges
    private func resizeHandle(at point: CGPoint) -> ResizeHandle? {
        let handles = allHandleRects()

        // Check corners first (they should have priority over edges)
        let corners: [ResizeHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        for handle in corners {
            if let rect = handles[handle] {
                let hitRect = rect.insetBy(dx: -handleHitMargin, dy: -handleHitMargin)
                if hitRect.contains(point) {
                    return handle
                }
            }
        }

        // Then check edges
        let edges: [ResizeHandle] = [.top, .bottom, .left, .right]
        for handle in edges {
            if let rect = handles[handle] {
                let hitRect = rect.insetBy(dx: -handleHitMargin, dy: -handleHitMargin)
                if hitRect.contains(point) {
                    return handle
                }
            }
        }

        return nil
    }

    // MARK: - Drawing Start

    /// Begins a new drawing operation, notifying the delegate to clear other screens
    private func beginDrawing(at point: CGPoint) {
        controls.isFullScreen = false
        hoveredTarget = nil
        interactionState = .drawing(origin: point)
        selectionRect = .zero
        showOverlay = true
        delegate?.areaSelectionViewDidBeginDrawing(self)
    }

    // MARK: - Resize Logic

    /// Applies resize for a given handle, constraining axis movement for edge handles
    private func applyResize(handle: ResizeHandle, to point: CGPoint) {
        var newRect = selectionRect

        switch handle {
        // Corner handles: free resize from the opposite corner
        case .topLeft:
            newRect = rectFrom(CGPoint(x: selectionRect.maxX, y: selectionRect.minY), to: point)
        case .topRight:
            newRect = rectFrom(CGPoint(x: selectionRect.minX, y: selectionRect.minY), to: point)
        case .bottomLeft:
            newRect = rectFrom(CGPoint(x: selectionRect.maxX, y: selectionRect.maxY), to: point)
        case .bottomRight:
            newRect = rectFrom(CGPoint(x: selectionRect.minX, y: selectionRect.maxY), to: point)

        // Edge handles: only move the affected edge, keep perpendicular axis fixed
        case .top:
            let newMaxY = max(selectionRect.minY + minimumSize, point.y)
            newRect = CGRect(
                x: selectionRect.minX,
                y: selectionRect.minY,
                width: selectionRect.width,
                height: newMaxY - selectionRect.minY
            )
        case .bottom:
            let newMinY = min(selectionRect.maxY - minimumSize, point.y)
            newRect = CGRect(
                x: selectionRect.minX,
                y: newMinY,
                width: selectionRect.width,
                height: selectionRect.maxY - newMinY
            )
        case .left:
            let newMinX = min(selectionRect.maxX - minimumSize, point.x)
            newRect = CGRect(
                x: newMinX,
                y: selectionRect.minY,
                width: selectionRect.maxX - newMinX,
                height: selectionRect.height
            )
        case .right:
            let newMaxX = max(selectionRect.minX + minimumSize, point.x)
            newRect = CGRect(
                x: selectionRect.minX,
                y: selectionRect.minY,
                width: newMaxX - selectionRect.minX,
                height: selectionRect.height
            )
        }

        selectionRect = newRect
    }

    // MARK: - Cursor Management

    private func updateCursor(at point: CGPoint) {
        guard !controls.isFullScreen else {
            NSCursor.arrow.set()
            return
        }
        guard case .adjusting = interactionState else {
            NSCursor.crosshair.set()
            return
        }

        if let container = buttonContainer, container.frame.contains(point) {
            NSCursor.arrow.set()
        } else if let handle = resizeHandle(at: point) {
            cursorForHandle(handle).set()
        } else if selectionRect.contains(point) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    /// Returns the native macOS frame resize cursor for a given handle position
    private func cursorForHandle(_ handle: ResizeHandle) -> NSCursor {
        let directions: NSCursor.FrameResizeDirection.Set = [.inward, .outward]

        switch handle {
        case .topLeft:
            return .frameResize(position: .topLeft, directions: directions)
        case .top:
            return .frameResize(position: .top, directions: directions)
        case .topRight:
            return .frameResize(position: .topRight, directions: directions)
        case .left:
            return .frameResize(position: .left, directions: directions)
        case .right:
            return .frameResize(position: .right, directions: directions)
        case .bottomLeft:
            return .frameResize(position: .bottomLeft, directions: directions)
        case .bottom:
            return .frameResize(position: .bottom, directions: directions)
        case .bottomRight:
            return .frameResize(position: .bottomRight, directions: directions)
        }
    }

    // MARK: - Helpers

    private func rectFrom(_ pointA: CGPoint, to pointB: CGPoint) -> CGRect {
        CGRect(
            x: min(pointA.x, pointB.x),
            y: min(pointA.y, pointB.y),
            width: abs(pointB.x - pointA.x),
            height: abs(pointB.y - pointA.y)
        )
    }

    private func clampToView(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: max(0, min(point.x, bounds.width)),
            y: max(0, min(point.y, bounds.height))
        )
    }

    private func enforceMinimumSize() {
        if selectionRect.width < minimumSize {
            selectionRect.size.width = minimumSize
        }
        if selectionRect.height < minimumSize {
            selectionRect.size.height = minimumSize
        }
    }

    private func confirmSelectionIfValid() {
        if isAwaitingSelection, let hoveredTarget { lockTarget(hoveredTarget) }
        guard selectionRect.width >= minimumSize && selectionRect.height >= minimumSize else { return }

        // Convert from view coordinates to screen coordinates
        // The view fills the panel, which covers the screen frame
        let screenOrigin = screen.frame.origin
        var screenRect = CGRect(
            x: screenOrigin.x + selectionRect.origin.x,
            y: screenOrigin.y + selectionRect.origin.y,
            width: selectionRect.width,
            height: selectionRect.height
        )

        // A window can span displays. Its capture and border must use the same
        // complete frame even though this view only draws the part on its screen.
        if let selectedWindow {
            screenRect = WindowHitRegion.appKitRect(WindowHitRegion.currentFrame(for: selectedWindow.windowID) ?? selectedWindow.frame,
                primaryScreenTop: NSScreen.screens.first?.frame.maxY ?? 0)
        }

        delegate?.areaSelectionView(self, didConfirmSelection: screenRect, on: screen)
    }
}
