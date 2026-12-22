import AppKit
import Observation
import SwiftUI
import os

struct SelectionConfiguration {
    var freeze = true
    var shadow = true
    var readout = SelectionReadout.positionAndSize
    /// How long Self-Timer counts down between the selection and the screenshot.
    var selfTimerSeconds = 5.0
    /// Capture Screen highlights this display until the pointer moves; nil starts at the one under the pointer.
    var preferredDisplayID: CGDirectDisplayID?
}

enum CaptureSelection {
    case image(CGImage, kind: CaptureKind, scale: Double)
    /// Pixels to recognize text in, and where they were on screen, so feedback can appear there.
    case text(CGImage, region: CGRect)
    case scrolling(region: CGRect, displayID: CGDirectDisplayID)
}

/// One selection owns its snapshots and panels. Completion transfers immutable
/// pixels before releasing those resources; cancelling never produces a result.
@MainActor @Observable
final class CaptureSelector {
    private(set) var isActive = false
    private(set) var kind: CaptureKind = .area
    private(set) var selection: CGRect?
    private(set) var pointer = NSEvent.mouseLocation
    private(set) var selectedWindowFrame: CGRect?
    private(set) var selectedDisplayID: CGDirectDisplayID?
    /// True until window targets and any frozen snapshot are ready. The selection surface is already
    /// visible and interactive; a confirmation made meanwhile runs at once if `hasFrozenTarget`, else as
    /// soon as loading finishes.
    private(set) var isLoading = false
    private var confirmWhenLoaded = false
    var errorMessage: String?
    private var configuration = SelectionConfiguration()
    private var displays: [SelectionDisplay] = []
    private var windows: [WindowTarget] = []
    private var selectedWindowID: CGWindowID?
    private var shadowInverted = false
    private var hasPointerInteraction = false
    private var drag: SelectionDrag?
    private var isAdjusting = false
    private var cursorProbe = CursorOverrideProbe()
    private var panels: [SelectionPanel] = []
    private var adjustmentPanel: NSPanel?
    /// Window pixels for window selection: the window under the pointer when the capture started, then
    /// every other window. The frozen displays are in `displays`.
    private var frozenWindows: [FrozenCaptureSet] = []
    /// Why the windows could not be frozen while selecting an area, which doesn't need them. Switching to
    /// window selection reports it.
    private var windowFailure: Error?
    private var operation: Task<Void, Never>?
    private var screenObservation: NSObjectProtocol?
    private var requestID = UUID()
    private var completion: ((Result<CaptureSelection, Error>) -> Void)?
    private let capture = StillCaptureService()
    private let renderer = SelectionRenderer()
    private let logger = Logger(subsystem: "local.markus.Shotty", category: "CaptureSelection")

    func begin(kind: CaptureKind, configuration: SelectionConfiguration,
               completion: @escaping (Result<CaptureSelection, Error>) -> Void) {
        cancel()
        isActive = true
        self.kind = kind
        self.configuration = configuration
        self.completion = completion
        let request = UUID()
        requestID = request
        pointer = NSEvent.mouseLocation
        hasPointerInteraction = false
        cursorProbe = CursorOverrideProbe()
        isLoading = true
        confirmWhenLoaded = false
        errorMessage = nil
        let screenLayout = SelectionScreenLayout.current
        // Invalidate actual topology/geometry changes, not an unrelated screen-parameter notification.
        screenObservation = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.requestID == request else { return }
                    let current = SelectionScreenLayout.current
                    guard current != screenLayout else {
                        self.logger.info("Ignored screen-parameter notification with unchanged capture geometry")
                        return
                    }
                    self.logger.error("Capture cancelled for screen geometry: before=\(String(describing: screenLayout), privacy: .public) after=\(String(describing: current), privacy: .public)")
                    self.finish(.failure(FrozenCaptureFailure.targetChanged))
                }
            }
        guard CGPreflightScreenCaptureAccess() else { return finish(.failure(CaptureFailure.permissionRequired)) }
        let screens = NSScreen.screens
        displays = screens.compactMap { screen in
            screen.displayID.map { SelectionDisplay(id: $0, frame: screen.frame, scale: screen.backingScaleFactor, image: nil) }
        }
        if kind == .fullscreen { selectedDisplayID = configuration.preferredDisplayID ?? display(at: pointer)?.id }
        // Without freezing, the surface appears at once over the live screen.
        if !freezes { showPanels() }
        operation = Task { [self] in
            do {
                // The displays freeze at once, while the windows are listed.
                async let frozenDisplays = freezes ? Self.freeze(displays, with: capture) : nil
                // Only area and window selection target windows; the other modes skip listing and freezing them.
                // Listing takes milliseconds, so hovering highlights windows at once, while freezing them all can
                // take a second or more. A confirmation waits only for the pixels it outputs.
                let targets = try await selectsWindows ? WindowTarget.onScreen(screens, includesShotty: true) : []
                try Task.checkCancellation()
                guard requestID == request else { return }
                windows = targets
                if freezes {
                    // The displays freeze before the surface appears: a window over the pointer ends the hover of
                    // the app beneath, so its tooltips and hover states would fade out of the frozen pixels. The
                    // surface then shows those pixels from its first frame. Window capture outputs the window's
                    // own pixels, so the window under the pointer freezes first too. Area capture skips that
                    // wait; a window picked after Space may lose its hover state.
                    let hovered = kind == .window ? windowUnderPointer?.id : nil
                    async let hoveredWindow = Self.freeze(window: hovered)
                    let frozen = try await frozenDisplays
                    let hoveredSet = try await hoveredWindow
                    guard requestID == request, !Task.isCancelled, let frozen else { try? await hoveredSet?.close(); return }
                    frozenWindows = hoveredSet.map { [$0] } ?? []
                    displays = frozen
                    showPanels()
                    if selectsWindows {
                        // The hovered window keeps the pixels it had before the surface appeared.
                        let set = try await FrozenCaptureSet.acquire(.windows,
                            excludingWindowIDs: overlayWindowIDs.union(hovered.map { [$0] } ?? []))
                        guard requestID == request, !Task.isCancelled else { try? await set.close(); return }
                        frozenWindows.append(set)
                        // Only windows with frozen pixels are selectable; others would export live content.
                        windows.removeAll { target in frozenSnapshot(of: target.id, shadow: false) == nil }
                    }
                }
                // A window picked with Tab stays picked; one that lost its pixels gives way to the window under the pointer.
                if kind == .window, !windows.contains(where: { $0.id == selectedWindowID }) { selectWindow(windowUnderPointer) }
                isLoading = false
                redraw()
                if confirmWhenLoaded { confirm() }
            } catch is CancellationError { }
            catch {
                // A freeze abandoned by an early confirmation must not fail the capture it no longer serves.
                guard requestID == request, !Task.isCancelled else { return }
                // The current mode, not the one the capture started in: Space may have changed it.
                if self.kind == .area, hasFrozenTarget { windowFailure = error } else { finish(.failure(error)) }
            }
        }
    }

    /// Every display's pixels as they are now, in the order given.
    private nonisolated static func freeze(_ displays: [SelectionDisplay], with capture: StillCaptureService) async throws -> [SelectionDisplay] {
        try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (index, display) in displays.enumerated() {
                group.addTask { (index, try await capture.display(id: display.id)) }
            }
            var frozen = displays
            for try await (index, image) in group {
                let display = displays[index]
                frozen[index] = SelectionDisplay(id: display.id, frame: display.frame, scale: display.scale, image: image)
            }
            return frozen
        }
    }

    /// Freezes one window, with and without its shadow; nil without a window.
    private nonisolated static func freeze(window: CGWindowID?) async throws -> FrozenCaptureSet? {
        guard let window else { return nil }
        return try await FrozenCaptureSet.acquire(.window(window), excludingWindowIDs: [])
    }

    /// A window's frozen pixels with or without its shadow, and the set holding them.
    private func frozenSnapshot(of id: CGWindowID, shadow: Bool) -> (set: FrozenCaptureSet, snapshot: FrozenWindowSnapshot)? {
        for set in frozenWindows {
            if let snapshot = set.windows.first(where: { $0.windowID == id && $0.includesShadow == shadow }) { return (set, snapshot) }
        }
        return nil
    }

    /// Covers every display with a selection surface and gives keyboard focus to the one under the pointer.
    private func showPanels() {
        pointer = NSEvent.mouseLocation
        for display in displays {
            let view = SelectionView(selector: self, display: display)
            let panel = SelectionPanel.covering(display.frame, content: view)
            panels.append(panel)
            panel.orderFrontRegardless()
            // Inclusive of the top edge, where the pointer rests after using the menu bar.
            if NSMouseInRect(pointer, display.frame, false) { panel.makeKey(); panel.makeFirstResponder(view) }
        }
        settleCursor()
        updatePointer(pointer, modifiers: [])
    }

    /// Area and window selection switch into each other with Space; the other modes never pick a window.
    private var selectsWindows: Bool { kind == .area || kind == .window }

    /// Scrolling capture and Self-Timer take their pixels after the selection, so they select on the live screen.
    private var freezes: Bool { configuration.freeze && kind != .scrolling && kind != .selfTimer }

    /// Area, scrolling and text selection draw a region; window and screen capture pick a target
    /// under the pointer instead.
    var drawsRegion: Bool { kind != .window && kind != .fullscreen }

    /// The area selection's cursor for drawing and adjusting a region; the normal arrow for picking
    /// a window or display. Set directly as well as through cursor rects, because Shotty is not
    /// the active app and the frontmost app may otherwise keep its cursor.
    var cursor: NSCursor {
        drawsRegion ? .areaSelection(at: pointer, adjusting: isAdjusting ? selection : nil, drag: drag) : .arrow
    }

    /// Does nothing once a confirmed selection has hidden its surfaces: a set then would put the
    /// crosshair over the app underneath.
    func updateCursor() {
        guard panels.contains(where: \.isVisible) else { return }
        cursorProbe.check(context: cursorContext)
        let cursor = cursor
        cursor.set()
        cursorProbe.expect(cursor)
    }

    /// Sets the cursor until the system shows it, for moments the window server may still reject
    /// it: as the surfaces appear, and as the pointer enters another display's surface.
    func settleCursor() {
        NSCursor.settle { [weak self] in
            guard let self, isActive else { return nil }
            updateCursor()
            return cursor
        }
    }

    /// What might compete for the cursor, for the cursor probe's log line: the frontmost app, the
    /// key state of the panel under the pointer, the window the window server has under the pointer,
    /// Shotty's windows, and how long Shotty has run. `atPointer` names another app's window when one
    /// sits above the selection surface.
    private var cursorContext: String {
        let panel = panels.first { NSMouseInRect(pointer, $0.frame, false) }
        let hours = NSRunningApplication.current.launchDate.map { Date().timeIntervalSince($0) / 3600 } ?? -1
        let name: (NSWindow) -> String = { String(describing: type(of: $0)) }
        let visible = NSApp.windows.filter(\.isVisible).map(name).joined(separator: ",")
        let front = NSWorkspace.shared.frontmostApplication.map { $0.bundleIdentifier ?? $0.localizedName ?? "unnamed" }
        let number = NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0)
        let atPointer = NSApp.window(withWindowNumber: number).map(name) ?? Self.foreignWindow(number)
        return "front=\(front ?? "none") panelKey=\(panel?.isKeyWindow ?? false) keyWindow=\(NSApp.keyWindow.map(name) ?? "none") "
            + "atPointer=\(atPointer) visible=[\(visible)] windows=\(NSApp.windows.count) uptime=\(String(format: "%.1f", hours)) h"
    }

    /// Another app's window as its owner and level, for the cursor probe.
    private static func foreignWindow(_ number: Int) -> String {
        let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]])?.first
        let owner = info?[kCGWindowOwnerName as String] as? String ?? "unknown"
        return "\(owner)@\(info?[kCGWindowLayer as String] as? Int ?? 0)"
    }

    /// Sets the cursor and the cursor rects after the selection's state changed.
    private func refreshCursor() {
        panels.forEach { $0.invalidateCursorRects(for: $0.contentView!) }
        updateCursor()
    }

    /// Makes the panel under a dragged pointer key and sets the cursor again. The pressed panel keeps
    /// receiving the drag on other displays, but an inactive app can set the cursor only over its key
    /// window, so the crosshair would otherwise turn into the arrow there.
    func dragFocus(at point: CGPoint) {
        if let panel = panels.first(where: { NSMouseInRect(point, $0.frame, false) }), !panel.isKeyWindow {
            panel.makeKey()
            panel.makeFirstResponder(panel.contentView)
        }
        updateCursor()
    }

    /// The selection surfaces and their controls. Captures leave these out and keep every other
    /// Shotty window, so thumbnails and Settings stay visible while selecting.
    private var overlayWindowIDs: Set<CGWindowID> {
        Set((panels + [adjustmentPanel].compactMap { $0 }).map { CGWindowID($0.windowNumber) })
    }

    func changeMode(_ newKind: CaptureKind) {
        guard isActive, drag == nil else { return }
        if newKind == .window, let windowFailure { return finish(.failure(windowFailure)) }
        kind = newKind
        selection = nil
        isAdjusting = false
        adjustmentPanel?.close()
        adjustmentPanel = nil
        refreshCursor()
        updatePointer(pointer, modifiers: [])
    }

    func updatePointer(_ point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        pointer = point
        if kind == .window {
            shadowInverted = modifiers.contains(.option)
            selectWindow(windowUnderPointer)
        } else if kind == .fullscreen {
            // The preferred display stays highlighted until the pointer moves.
            if hasPointerInteraction, let display = display(at: point) { selectedDisplayID = display.id }
        } else if var drag {
            drag.update(to: point, square: modifiers.contains(.shift), centered: modifiers.contains(.option))
            self.drag = drag
            selection = drag.rect
        }
        redraw()
    }

    func mouseMoved(at point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        hasPointerInteraction = true
        updatePointer(point, modifiers: modifiers)
    }

    func modifiersChanged(_ modifiers: NSEvent.ModifierFlags) {
        // Flags events have no reliable mouse location. Preserve a keyboard-selected window.
        if kind == .window { shadowInverted = modifiers.contains(.option); redraw() }
        else { updatePointer(pointer, modifiers: modifiers) }
    }

    /// The frontmost window under the pointer; `windows` is ordered front to back.
    private var windowUnderPointer: WindowTarget? { windows.first { $0.frame.contains(pointer) } }

    private func selectWindow(_ target: WindowTarget?) {
        selectedWindowID = target?.id
        selectedWindowFrame = target?.frame
    }

    private func display(at point: CGPoint) -> SelectionDisplay? {
        displays.first { NSMouseInRect(point, $0.frame, false) }
    }

    func mouseDown(at point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        switch kind {
        case .window:
            updatePointer(point, modifiers: modifiers)
            return confirm()
        case .fullscreen:
            guard let display = display(at: point) else { return }
            selectedDisplayID = display.id
            redraw()
            return confirm()
        default: break
        }
        let drag = SelectionDrag(at: point, adjusting: isAdjusting ? selection : nil)
        self.drag = drag
        selection = drag.rect
        updatePointer(point, modifiers: modifiers)
        updateCursor()
    }

    func mouseUp(at point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard drag != nil else { return }
        updatePointer(point, modifiers: modifiers)
        drag = nil
        guard let selection, selection.width >= 2, selection.height >= 2 else {
            self.selection = nil
            refreshCursor()
            redraw()
            return
        }
        // A scrolling region is always adjustable, so sticky headers can be excluded before Start.
        if isAdjusting || kind == .scrolling { isAdjusting = true; showAdjustment(); refreshCursor(); redraw() }
        else { confirm() }
    }

    func keyDown(_ event: NSEvent) {
        switch event.keyCode {
        case 53: cancel()
        case 36, 76: confirm()
        case 49:
            guard !event.isARepeat else { return }
            if drag != nil {
                drag?.setSpace(true, at: pointer)
                updateCursor()
            } else if selectsWindows {
                changeMode(kind == .window ? .area : .window)
            }
        case 48 where kind == .window:
            let underPointer = windows.filter { $0.frame.contains(pointer) }
            let choices = hasPointerInteraction && !underPointer.isEmpty ? underPointer : windows
            guard !choices.isEmpty else { return }
            let current = choices.firstIndex(where: { $0.id == selectedWindowID }) ?? -1
            let index = (current + (event.modifierFlags.contains(.shift) ? choices.count - 1 : 1)) % choices.count
            selectWindow(choices[max(0, index)])
            redraw()
        case 48 where kind == .fullscreen:
            guard let current = displays.firstIndex(where: { $0.id == selectedDisplayID }) else { return }
            let step = event.modifierFlags.contains(.shift) ? displays.count - 1 : 1
            selectedDisplayID = displays[(current + step) % displays.count].id
            redraw()
        case 123...126 where drawsRegion:
            if selection == nil {
                selection = CGRect(x: pointer.x, y: pointer.y - 100, width: 100, height: 100)
            }
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
            // One assignment: mutating the observed property in place conflicts with its own read.
            selection = selection.map { SelectionGeometry.nudged($0, dx: dx, dy: dy, resizes: event.modifierFlags.contains(.option)) }
            isAdjusting = true
            showAdjustment()
            refreshCursor()
            redraw()
        default: break
        }
    }

    func keyUp(_ event: NSEvent) {
        guard event.keyCode == 49, drag != nil else { return }
        drag?.setSpace(false, at: pointer)
        updateCursor()
    }

    func setDimension(width: Double?, height: Double?) {
        guard var selection else { return }
        let scale = SelectionGeometry.outputScale(for: selection, displays: displays)
        if let width, width.isFinite { selection.size.width = max(1, min(30_000, width)) / scale }
        if let height, height.isFinite { selection.size.height = max(1, min(30_000, height)) / scale }
        self.selection = selection
        redraw()
    }

    /// Option inverts the shadow setting for one window capture.
    private var includesShadow: Bool { configuration.shadow != shadowInverted }

    /// True once the pixels a confirmation outputs are frozen: the displays, or in window selection the
    /// picked window. Other windows may still be freezing.
    private var hasFrozenTarget: Bool {
        guard kind == .window else { return displays.first?.image != nil }
        return selectedWindowID.flatMap { frozenSnapshot(of: $0, shadow: includesShadow) } != nil
    }

    func confirm() {
        guard isActive else { return }
        guard !isLoading || hasFrozenTarget else { confirmWhenLoaded = true; return }
        if kind == .window {
            guard let id = selectedWindowID, let target = windows.first(where: { $0.id == id }) else { return }
            let shadow = includesShadow
            if freezes {
                // A window without the chosen frozen variant must not fall back to live pixels.
                guard let (set, snapshot) = frozenSnapshot(of: id, shadow: shadow) else {
                    finish(.failure(CaptureFailure.targetUnavailable))
                    return
                }
                produce { .image(try await set.image(for: snapshot.raster), kind: .window,
                                 scale: Double(snapshot.pointPixelScale)) }
            } else {
                let scale = Double(displays.first(where: { $0.frame.intersects(target.frame) })?.scale ?? 1)
                produce { [capture] in
                    .image(try await capture.window(id: id, shadow: shadow), kind: .window, scale: scale)
                }
            }
            return
        }
        if kind == .fullscreen {
            guard let display = displays.first(where: { $0.id == selectedDisplayID }) else { return }
            // Frozen displays already hold their pixels; live ones are taken once the surface is gone.
            let overlays = overlayWindowIDs
            produce { [capture] in
                let image = if let frozen = display.image { frozen } else { try await capture.display(id: display.id, excluding: overlays) }
                return .image(image, kind: .fullscreen, scale: Double(display.scale))
            }
            return
        }
        guard let selection, selection.width >= 1, selection.height >= 1,
              displays.contains(where: { $0.frame.intersects(selection) }) else { return }
        if kind == .scrolling {
            guard let display = displays.first(where: { $0.frame.contains(selection) }) else {
                errorMessage = "Keep the region on one display."
                redraw()
                return
            }
            finish(.success(.scrolling(region: selection, displayID: display.id)))
            return
        }
        let (kind, displays, freeze, overlays) = (kind, displays, freezes, overlayWindowIDs)
        let countdown = kind == .selfTimer ? configuration.selfTimerSeconds : nil
        produce { [capture, renderer, weak self] in
            var overlays = overlays
            if let countdown {
                overlays.formUnion(try await SelfTimerCountdown.run(seconds: countdown, over: selection) { self?.cancel() })
            }
            var images = displays
            if !freeze {
                images = []
                for display in displays where display.frame.intersects(selection) {
                    let image = try await capture.display(id: display.id, excluding: overlays)
                    images.append(SelectionDisplay(id: display.id, frame: display.frame, scale: display.scale, image: image))
                }
            }
            let image = try await renderer.compose(region: selection, displays: images)
            if kind == .text { return .text(image, region: selection) }
            return .image(image, kind: kind, scale: Double(SelectionGeometry.outputScale(for: selection, displays: images)))
        }
    }

    /// Hides the selection surface and finishes with the result of `work`.
    private func produce(_ work: @escaping @MainActor () async throws -> CaptureSelection) {
        let request = requestID
        hidePanels()
        // Windows may still be freezing; this capture no longer needs them.
        operation?.cancel()
        operation = Task {
            do {
                let result = try await work()
                guard requestID == request, !Task.isCancelled else { return }
                finish(.success(result))
            } catch is CancellationError { }
            catch { if requestID == request { finish(.failure(error)) } }
        }
    }

    func cancel() {
        guard isActive else { return }
        let callback = completion
        cleanup()
        callback?(.failure(CancellationError()))
    }

    private func finish(_ result: Result<CaptureSelection, Error>) {
        let callback = completion
        cleanup()
        callback?(result)
    }

    private func cleanup() {
        if let report = cursorProbe.report { logger.notice("\(report, privacy: .public)") }
        requestID = UUID()
        operation?.cancel()
        operation = nil
        hidePanels()
        panels.removeAll()
        if let screenObservation { NotificationCenter.default.removeObserver(screenObservation) }
        screenObservation = nil
        let sets = frozenWindows
        frozenWindows = []
        if !sets.isEmpty { Task { for set in sets { try? await set.close() } } }
        windowFailure = nil
        displays.removeAll()
        windows.removeAll()
        selectedWindowID = nil
        selectedWindowFrame = nil
        selectedDisplayID = nil
        selection = nil
        drag = nil
        shadowInverted = false
        isAdjusting = false
        isActive = false
        isLoading = false
        confirmWhenLoaded = false
        completion = nil
    }

    private func hidePanels() {
        panels.forEach { $0.orderOut(nil) }
        adjustmentPanel?.close()
        adjustmentPanel = nil
    }

    private func redraw() {
        panels.forEach {
            $0.contentView?.needsDisplay = true
            ($0.contentView as? SelectionView)?.updateAccessibility()
        }
        positionStartCapture()
    }

    var accessibleWindowTitle: String? { windows.first { $0.id == selectedWindowID }?.title }
    /// Adjust Selection keeps keyboard focus while its fields are in use.
    var adjustmentIsKey: Bool { adjustmentPanel?.isKeyWindow == true }

    private func showAdjustment() {
        guard adjustmentPanel == nil, let selection else { return }
        if kind == .scrolling { return showStartCapture() }
        let panel = SelectionPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "Adjust Selection"
        panel.level = Chrome.floatingLevel
        panel.contentView = NSHostingView(rootView: SelectionAdjustment(selector: self))
        panel.setContentSize(NSSize(width: 430, height: 70))
        let visible = NSScreen.screens.first(where: { $0.frame.contains(pointer) })?.visibleFrame ?? .zero
        panel.setFrameOrigin(CGPoint(x: max(visible.minX, min(selection.minX, visible.maxX - 430)),
                                     y: max(visible.minY, selection.minY - 100)))
        adjustmentPanel = panel
        panel.orderFrontRegardless()
    }

    /// Scrolling confirms with a single Start Capture control that follows the region's bottom edge.
    /// Return and Escape still reach the key selection surface.
    private func showStartCapture() {
        let panel = NonKeyPanel(contentRect: CGRect(x: 0, y: 0, width: 170, height: 46),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Clicking a selection panel brings it to the front of its level, so stay one level above.
        panel.level = NSWindow.Level(Chrome.floatingLevel.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: Button { [weak self] in self?.confirm() } label: {
            Label("Start Capture", systemImage: "arrow.down")
        }
        .buttonStyle(.overlayCapsule)
        .help("Drag the edges to exclude fixed headers or footers. Arrow keys move the region; Option-arrow keys resize it.")
        .frame(maxWidth: .infinity, maxHeight: .infinity))
        adjustmentPanel = panel
        positionStartCapture()
        panel.orderFrontRegardless()
    }

    private func positionStartCapture() {
        guard kind == .scrolling, let panel = adjustmentPanel, let selection else { return }
        let center = CGPoint(x: selection.midX, y: selection.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else { return }
        // Below the region, else just inside its bottom edge, where Auto Scroll appears once the
        // capture starts. Never above it: the button would jump across a tall region while it is
        // moved or resized toward the bottom of the screen.
        let candidates = SelectionGeometry.attachedOrigins(size: panel.frame.size, to: selection, within: screen.frame, gap: 2)
        guard let origin = SelectionGeometry.firstClearOrigin([candidates[0], candidates[2]], size: panel.frame.size,
                                                              avoiding: [], within: screen.frame),
              panel.frame.origin != origin else { return }
        panel.setFrameOrigin(origin)
    }

    var pixelDimensions: CGSize {
        guard let selection else { return .zero }
        let scale = SelectionGeometry.outputScale(for: selection, displays: displays)
        return CGSize(width: ceil(selection.width * scale), height: ceil(selection.height * scale))
    }

    var drawsHandles: Bool { isAdjusting }
    /// The pointer readout helps while drawing a region, as far as Settings allow. It stays away once
    /// one exists and while picking a window or display; errors are always shown.
    var readout: SelectionDrawing.Readout? {
        configuration.readout.content(error: errorMessage, isDrawing: drawsRegion, hasRegion: selection != nil,
                                      isDragging: drag != nil, size: pixelDimensions)
    }
}

private struct SelectionAdjustment: View {
    @Bindable var selector: CaptureSelector
    var body: some View {
        HStack {
            Text("W")
            TextField("Width in pixels", value: Binding(get: { Double(selector.pixelDimensions.width) },
                set: { selector.setDimension(width: $0, height: nil) }), format: .number).frame(width: 66)
            Text("H")
            TextField("Height in pixels", value: Binding(get: { Double(selector.pixelDimensions.height) },
                set: { selector.setDimension(width: nil, height: $0) }), format: .number).frame(width: 66)
            Button("Cancel") { selector.cancel() }.keyboardShortcut(.cancelAction)
            Button("Capture") { selector.confirm() }.keyboardShortcut(.defaultAction)
        }
        .padding(12)
        .help("Drag the edges or use the arrow keys to adjust. Option-arrow keys resize.")
    }
}

private final class SelectionView: NSView {
    private unowned let selector: CaptureSelector
    private let display: SelectionDisplay
    /// Created once; drawing a fresh wrapper per frame would redecode the snapshot.
    private let displayImage: NSImage?
    private var tracking: NSTrackingArea?

    init(selector: CaptureSelector, display: SelectionDisplay) {
        self.selector = selector
        self.display = display
        displayImage = display.image.map { NSImage(cgImage: $0, size: display.frame.size) }
        super.init(frame: CGRect(origin: .zero, size: display.frame.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        let label = switch selector.kind {
        case .scrolling: "Scrolling capture. Drag to select the scrolling part of the screen. Arrow keys adjust. Return starts. Escape cancels."
        case .fullscreen: "Screen capture. Click a display or press Tab to pick it. Return captures the highlighted display. Escape cancels."
        case .selfTimer: "Self-timer capture. Drag to select. Arrow keys adjust. Return starts the countdown. Escape cancels."
        default: "Capture selection. Drag to select. Arrow keys adjust. Return captures. Escape cancels."
        }
        setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    func updateAccessibility() {
        let value: String
        if selector.kind == .window {
            value = selector.accessibleWindowTitle ?? "No window selected"
        } else if selector.kind == .fullscreen {
            value = selector.selectedDisplayID == display.id ? "This display" : "Another display"
        } else if let rect = selector.selection {
            let size = selector.pixelDimensions
            value = "X \(Int(rect.minX - display.frame.minX)), Y \(Int(display.frame.maxY - rect.maxY)), width \(Int(size.width)), height \(Int(size.height)) pixels"
        } else {
            value = "X \(Int(selector.pointer.x - display.frame.minX)), Y \(Int(display.frame.maxY - selector.pointer.y)) points"
        }
        guard accessibilityValue() as? String != value else { return }
        setAccessibilityValue(value)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: selector.cursor) }
    override func cursorUpdate(with event: NSEvent) { selector.updateCursor() }
    /// Keyboard focus follows the pointer across displays, taking it from any other Shotty window,
    /// such as an open editor, but not from Adjust Selection while its fields are in use. Only the key
    /// panel of an inactive app can set the cursor, and Escape and Return must reach the selection.
    override func mouseEntered(with event: NSEvent) {
        if !selector.adjustmentIsKey { takeKeyFocus() }
        selector.settleCursor()
    }
    /// A press starts the selection even on a panel that is not key yet; otherwise the first press
    /// would only make it key and the overlay would sit there with a frozen readout.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func takeKeyFocus() {
        guard let window, !window.isKeyWindow else { return }
        window.makeKey()
        window.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The frozen backdrop is in place from the surface's first frame, so nothing on screen changes
        // when it appears. Window capture outputs each window's own frozen pixels instead.
        displayImage?.draw(in: bounds)
        let local: (CGRect) -> CGRect = { $0.offsetBy(dx: -self.display.frame.minX, dy: -self.display.frame.minY) }
        // Nothing covers the screen until a region exists. A region is outlined in white with a
        // light grey wash; a hovered window or the picked display gets a blue tint.
        switch selector.kind {
        case .window:
            if let frame = selector.selectedWindowFrame { SelectionDrawing.drawWindowHighlight(local(frame)) }
        case .fullscreen:
            if selector.selectedDisplayID == display.id { SelectionDrawing.drawDisplayHighlight(bounds) }
        default:
            if let selection = selector.selection {
                let rect = local(selection)
                Chrome.drawSelection(rect)
                if selector.drawsHandles { SelectionDrawing.drawHandles(around: rect) }
            }
        }
        let point = CGPoint(x: selector.pointer.x - display.frame.minX, y: selector.pointer.y - display.frame.minY)
        guard let readout = selector.readout, bounds.contains(point) else { return }
        SelectionDrawing.drawReadout(readout, at: point, in: bounds, scale: display.scale)
    }

    private func point(_ event: NSEvent) -> CGPoint { window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation }
    override func mouseMoved(with event: NSEvent) {
        selector.mouseMoved(at: point(event), modifiers: event.modifierFlags)
        selector.updateCursor()
    }
    override func mouseDown(with event: NSEvent) {
        takeKeyFocus()
        selector.mouseDown(at: point(event), modifiers: event.modifierFlags)
    }
    override func mouseDragged(with event: NSEvent) {
        let point = point(event)
        selector.dragFocus(at: point)
        selector.updatePointer(point, modifiers: event.modifierFlags)
    }
    /// AppKit shows the arrow when a drag that crossed displays ends, so the cursor is set again once
    /// the release is handled. A confirmed or canceled selection has closed its panels by then.
    override func mouseUp(with event: NSEvent) {
        selector.mouseUp(at: point(event), modifiers: event.modifierFlags)
        DispatchQueue.main.async { [selector] in if selector.isActive { selector.updateCursor() } }
    }
    override func flagsChanged(with event: NSEvent) { selector.modifiersChanged(event.modifierFlags) }
    override func keyDown(with event: NSEvent) { selector.keyDown(event) }
    override func keyUp(with event: NSEvent) { selector.keyUp(event) }
}
