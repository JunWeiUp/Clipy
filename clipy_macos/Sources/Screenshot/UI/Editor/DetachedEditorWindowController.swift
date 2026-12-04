import Cocoa
@preconcurrency import Vision
import CoreImage

/// Editor window that intercepts Cmd+Q to close itself instead of quitting the app.
/// Uses performClose so windowShouldClose is called (triggers unsaved changes warning).
private class EditorWindow: EscapeClosingWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) && event.keyCode == 12 {  // Q
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Hosts a captured screenshot in a standalone editor window.
/// The image (with any overlay annotations baked in) is displayed in a fresh OverlayView
/// that fills the entire window. selectionRect == bounds == image size, so all coordinate
/// systems align trivially. No translation math needed.
@MainActor
class DetachedEditorWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private var overlayView: OverlayView?
    private var topBar: EditorChromeView?
    private var addCaptureHandler: AddCaptureOverlayHandler?
    private var ocrController: OCRResultController?
    private var zoomObserverTokens: [NSObjectProtocol] = []
    private static var activeControllers: [DetachedEditorWindowController] = []

    /// History entry ID — when set, "Done" button appears and commits edits back to history.
    private var historyEntryID: String?
    /// Snapshot of undo stack depth when last saved. Every annotation/image edit
    /// (draw, move, resize, delete, crop, flip) pushes an undo entry, so a change
    /// here means the user edited annotations or the image.
    private var lastSavedUndoDepth: Int = 0
    /// Snapshot of the post-processing (beautify/effects) state when last saved.
    /// Compared by value (Equatable) rather than via re-serialized bytes — the old
    /// string signature re-encoded PNGs / float JSON, which was unstable and caused
    /// spurious "Save changes?" prompts on close with no edits.
    private var lastSavedEditState: CaptureEditState = CaptureEditState()
    /// True if the image has never been output (copied, saved, etc.) — closing would lose the capture.
    /// Set to false on first output action. Editors opened from files start false.
    private var screenshotNeverOutput: Bool = true
    /// When true, force beautify off on open (image already has beautify baked in).
    private var disableBeautifyOnOpen: Bool = false
    private var initialEditState: CaptureEditState?

    /// Open an editor window with the given image (typically from captureSelectedRegion).
    /// When `disableBeautify` is true, beautify starts off regardless of UserDefaults
    /// (used when the image already has beautify baked in).
    ///
    /// `tool`, `color`, and `strokeWidth` are nil by default — when nil, the new
    /// EditorView keeps whatever its property initializers loaded from
    /// UserDefaults (the user's last-used choices). Pass explicit values only
    /// when a caller needs to force a specific state. Don't restore defaults
    /// here: writing `view.currentTool = .arrow` triggers the didSet that
    /// persists "arrow" globally, wiping the user's last-tool memory across
    /// the whole app.
    static func open(image: NSImage, tool: AnnotationTool? = nil, color: NSColor? = nil, strokeWidth: CGFloat? = nil, annotations: [Annotation] = [], historyEntryID: String? = nil, fromCapture: Bool = false, disableBeautify: Bool = false, editState: CaptureEditState? = nil) {
        let controller = DetachedEditorWindowController()
        controller.historyEntryID = historyEntryID
        controller.disableBeautifyOnOpen = disableBeautify
        controller.initialEditState = editState
        // Only warn about unsaved capture if the image came from a live capture (not a file on disk)
        controller.screenshotNeverOutput = fromCapture && historyEntryID == nil
        if activeControllers.isEmpty {
            NSApp.setActivationPolicy(.regular)
        }
        controller.show(image: image, tool: tool, color: color, strokeWidth: strokeWidth, annotations: annotations)
        activeControllers.append(controller)
    }

    private func show(image: NSImage, tool: AnnotationTool?, color: NSColor?, strokeWidth: CGFloat?, annotations: [Annotation]) {
        let imgSize = image.size
        // `NSScreen.screens` is empty with no attached display (e.g. a headless
        // session), so fall back to a fixed frame rather than trapping.
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let minW: CGFloat = 1000
        let minH: CGFloat = 400
        let maxW = screenFrame.width * 0.9
        let maxH = screenFrame.height * 0.9
        // Add space for top bar (32), bottom toolbar (44), options row (40), right toolbar (46), padding
        let chromeW: CGFloat = EditorChromeView.inspectorWidth + 60
        let chromeH: CGFloat = EditorChromeView.toolbarHeight + EditorChromeView.footerHeight + 60
        let winW = min(maxW, max(minW, imgSize.width + chromeW))
        let winH = min(maxH, max(minH, imgSize.height + chromeH))

        let win = EditorWindow(
            contentRect: NSRect(x: screenFrame.midX - winW/2,
                                y: screenFrame.midY - winH/2,
                                width: winW, height: winH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Timestamp suffix so multiple editor windows are distinguishable
        // in the Dock menu, Window menu, and Mission Control.
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        win.title = "macshot Editor — \(dateFmt.string(from: Date()))"
        // V3 unified title bar: an empty unified toolbar gives the 52pt row with
        // centred traffic lights; EditorChromeView draws the title and tools in it.
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbar = NSToolbar(identifier: "ClipyEditorTitlebar")
        win.toolbarStyle = .unified
        win.minSize = NSSize(width: minW, height: minH)
        win.maxSize = NSSize(width: screenFrame.width, height: screenFrame.height)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.collectionBehavior = [.fullScreenAuxiliary]

        // Create EditorView as the document view inside an NSScrollView
        let view = EditorView()
        view.frame = NSRect(origin: .zero, size: imgSize)
        view.autoresizingMask = []  // fixed size — scroll view handles viewport
        view.screenshotImage = image
        view.overlayDelegate = self
        // Only override the EditorView's own initializers when the caller
        // explicitly passed values — otherwise the user's persisted choices
        // (loaded from UserDefaults during EditorView init) survive intact.
        if let tool = tool { view.currentTool = tool }
        if let color = color { view.currentColor = color }
        if let strokeWidth = strokeWidth { view.currentStrokeWidth = strokeWidth }
        if disableBeautifyOnOpen {
            view.beautifyEnabled = false
        }

        // NSScrollView for native zoom/pan/centering.
        // The scroll view is inset from the top by the top bar height (32pt) so the
        // scrollbar and content don't go behind the top bar. Bottom/right toolbars
        // are handled via content insets since their sizes are dynamic.
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: EditorChromeView.toolbarHeight,
                                                    width: winW - EditorChromeView.inspectorWidth,
                                                    height: winH - EditorChromeView.toolbarHeight - EditorChromeView.footerHeight))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(white: 0.15, alpha: 1.0)
        // We handle magnification ourselves in OverlayView.scrollWheel/magnify
        // to avoid NSScrollView's internal elastic physics at the zoom boundary.
        // Setting allowsMagnification=false prevents NSScrollView from fighting our zoom.
        scrollView.allowsMagnification = false
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 8.0
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = false
        // Insets so user can scroll past document edges to see content behind toolbars:
        // bottom=80 (bottom toolbar + options row), right=46 (right toolbar)
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        // Extend scrollbar tracks to window edges (negate content insets effect on scrollers)
        scrollView.scrollerInsets = NSEdgeInsetsZero

        let clipView = CenteringClipView(frame: scrollView.contentView.frame)
        clipView.drawsBackground = true
        clipView.backgroundColor = NSColor(white: 0.15, alpha: 1.0)
        scrollView.contentView = clipView
        scrollView.documentView = view

        // Container holds scroll view + toolbars (toolbars are siblings, not inside scroll view)
        let container = EditorChromeView(frame: NSRect(origin: .zero, size: NSSize(width: winW, height: winH)))
        container.overlayView = view
        container.autoresizingMask = [.width, .height]
        container.addSubview(scrollView)

        // The chrome owns the title-bar row, inspector and footer.
        let topBar = container
        topBar.setWindowTitle(win.title)
        self.topBar = topBar

        // "Done" commits edits back to history. It's only revealed once the user
        // actually edits something (matching the overlay → editor flow, which has
        // no Done until you draw). Wire the action now; visibility is driven by
        // refreshDoneButtonVisibility() via the view's onContentChanged hook.
        topBar.onDone = { [weak self] in self?.commitToHistory() }
        view.onContentChanged = { [weak self] in
            self?.refreshDoneButtonVisibility()
            self?.topBar?.scheduleRefresh()
        }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            topBar.updateSizeLabel(width: cg.width, height: cg.height)
        }

        // Observe scroll view magnification for zoom label
        let updateZoom = { [weak topBar, weak scrollView] (_: Notification) in
            if let mag = scrollView?.magnification { topBar?.updateZoom(mag) }
        }
        // Block-based observers are not tied to `self`, so their tokens have to
        // be kept and removed by hand or every reopened editor leaves one behind.
        zoomObserverTokens = [
            NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scrollView, queue: .main, using: updateZoom),
            NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification, object: scrollView, queue: .main, using: updateZoom),
        ]

        // Set chrome parent BEFORE applySelection so toolbars are added to container, not documentView
        view.chromeParentView = container

        view.applySelection(NSRect(origin: .zero, size: imgSize))
        if !annotations.isEmpty { view.setAnnotations(annotations) }
        if let editState = initialEditState {
            view.applyCaptureEditState(editState)
        }

        // Settle any deferred state before snapshotting the clean baseline, so a
        // later draw can't mutate it and trigger a spurious "Save changes?" on
        // close. (The custom beautify background used to lazy-load inside the
        // beautifyConfig getter on first draw.)
        view.ensureCustomBeautifyBackgroundLoaded()

        // Snapshot the clean baseline for unsaved-changes detection.
        captureCleanBaseline(view)

        win.contentView = container
        AppWindowPresentation.bringToFront(win)
        win.makeFirstResponder(view)

        // Fit-to-window for large images: compute the magnification that makes
        // the image just fit the visible scroll viewport, capped at 1.0 so we
        // never zoom small images up. Without this, opening (e.g.) a 4284x5712
        // photo on a typical screen shows only the top-left corner at 1x (#161).
        // The scrollView's contentView bounds are valid after layout, which
        // happens during makeKeyAndOrderFront. clipView.bounds reflects the
        // inset-aware visible area.
        scrollView.layoutSubtreeIfNeeded()
        let visible = scrollView.contentView.bounds.size
        if imgSize.width > 0, imgSize.height > 0, visible.width > 0, visible.height > 0 {
            let fitMag = min(visible.width / imgSize.width, visible.height / imgSize.height)
            // Only scale down — leave small images at 1x.
            let initialMag = min(1.0, fitMag)
            // Clamp into the scroll view's allowed range.
            let clamped = max(scrollView.minMagnification, min(scrollView.maxMagnification, initialMag))
            if clamped < 0.999 {
                scrollView.magnification = clamped
                topBar.updateZoom(clamped)
            }
        }

        // Scroll to top so tall images start at the top, not the bottom.
        // Skipped when we fit-to-window because the centering clip view
        // already presents the whole image in view.
        if let docView = scrollView.documentView, scrollView.magnification >= 0.999 {
            docView.scroll(NSPoint(x: 0, y: docView.frame.maxY))
        }

        self.window = win
        self.overlayView = view
    }

    /// Record the current state as the "clean" baseline against which a close
    /// prompts (or doesn't). Call after open and after every save.
    private func captureCleanBaseline(_ view: OverlayView) {
        lastSavedUndoDepth = view.undoStack.count
        lastSavedEditState = view.captureEditState()
        refreshDoneButtonVisibility()
    }

    /// True if the user has edited anything since the clean baseline.
    private func isDirty() -> Bool {
        guard let view = overlayView else { return false }
        return view.undoStack.count != lastSavedUndoDepth
            || view.captureEditState() != lastSavedEditState
    }

    /// Show the "Done" (commit-to-history) button only when there are unsaved
    /// edits — like the overlay → editor flow, which has no Done until you draw.
    private func refreshDoneButtonVisibility() {
        if isDirty() {
            topBar?.showDoneButton()
        } else {
            topBar?.hideDoneButton()
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let view = overlayView else { return true }

        // Only warn when the user actually changed something since the editor's
        // clean baseline (captured at open, after existing annotations + edit
        // state were applied). Annotation/image edits bump the undo depth; beautify
        // and effects changes show up in the edit state, compared by value. We do
        // NOT byte-compare re-serialized state — that was unstable (re-encoded
        // PNGs / float JSON) and nagged on a pristine close. Same rule whether or
        // not the entry is linked to history.
        let hasChanges = view.undoStack.count != lastSavedUndoDepth
            || view.captureEditState() != lastSavedEditState

        guard hasChanges else { return true }

        let alert = NSAlert()
        alert.messageText = L("Save changes?")
        alert.informativeText = L("Your annotations will be lost if you close without saving.")
        alert.addButton(withTitle: L("Save & Close"))
        alert.addButton(withTitle: L("Discard"))
        alert.addButton(withTitle: L("Cancel"))
        alert.alertStyle = .warning

        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self = self else { return }
            switch response {
            case .alertFirstButtonReturn:
                // Save & Close — create history entry if needed, then save
                if self.historyEntryID == nil, let composited = view.captureSelectedRegion() {
                    let image = self.applyPostProcessing(composited)
                    self.ensureInHistory(compositedImage: image)
                }
                self.saveToHistory()
                sender.close()
            case .alertSecondButtonReturn:
                // Discard — close without saving, suppress re-triggering the warning
                self.historyEntryID = nil
                self.screenshotNeverOutput = false
                self.captureCleanBaseline(view)
                sender.close()
            default:
                break  // Cancel
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        for token in zoomObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        zoomObserverTokens = []
        overlayView?.reset()
        overlayView?.overlayDelegate = nil
        window?.contentView = nil
        overlayView = nil
        let closingWindow = window
        window = nil
        Self.activeControllers.removeAll { $0 === self }
        if Self.activeControllers.isEmpty {
            screenshotAppIntegration()?.returnFocusIfNeeded()
        }
    }

    /// Save current editor state to the linked history entry (without closing).
    private func saveToHistory(annotationData: CaptureAnnotationData? = nil) {
        guard let entryID = historyEntryID, let view = overlayView else { return }
        guard let composited = view.captureSelectedRegion() else { return }
        let finalImage = applyPostProcessing(composited)
        let data = annotationData ?? currentAnnotationData()
        ScreenshotHistory.shared.updateEntry(
            id: entryID,
            compositedImage: finalImage,
            rawImage: data?.rawImage,
            annotations: data?.annotations,
            editState: data?.editState)
        captureCleanBaseline(view)
        // Update floating thumbnail if it's still visible
        screenshotAppIntegration()?.refreshThumbnail(for: entryID, image: finalImage, annotationData: data)
    }

    /// Commit current editor state back to the history entry, then close.
    /// Commit current editor state: write it to the clipboard, persist to history
    /// (creating an entry when the editor was opened from a pin/thumbnail which
    /// had no linked entry), then close. Mirrors `overlayViewDidConfirm` so the
    /// "Done" button behaves like a confirm — the edited result reaches the
    /// clipboard and history instead of being silently dropped.
    private func commitToHistory() {
        guard let raw = overlayView?.captureSelectedRegion() else {
            window?.close()
            return
        }
        let image = applyPostProcessing(raw)
        let annotationData = currentAnnotationData()
        ImageEncoder.copyToClipboard(image)
        playCopySound()
        // ensureInHistory creates an entry when historyEntryID is nil (pin/thumbnail
        // entry path); otherwise it no-ops and saveToHistory updates the existing one.
        autoSaveToHistoryIfNeeded(compositedImage: image, annotationData: annotationData)
        window?.close()
        // Show a new floating thumbnail with the saved image.
        if let entryID = historyEntryID {
            screenshotAppIntegration()?.showFloatingThumbnail(image: image, annotationData: annotationData, historyEntryID: entryID, captureScreenRect: nil)
        }
    }

    /// Called by output actions (copy, save, etc.) to persist changes to history.
    private func autoSaveToHistoryIfNeeded(compositedImage: NSImage, annotationData: CaptureAnnotationData? = nil) {
        screenshotNeverOutput = false
        ensureInHistory(compositedImage: compositedImage, annotationData: annotationData)
        if historyEntryID != nil {
            saveToHistory(annotationData: annotationData)
        }
    }

    private func currentAnnotationData() -> CaptureAnnotationData? {
        guard let view = overlayView else { return nil }
        let annotations = view.annotations.filter { $0.isMovable }
        let editState = view.captureEditState()
        guard !annotations.isEmpty || editState.hasPostProcessing,
              let rawImage = view.captureSelectedRegionRaw() else { return nil }
        return CaptureAnnotationData(
            rawImage: rawImage,
            annotations: annotations,
            editState: editState.hasPostProcessing ? editState : nil
        )
    }

    /// Apply image effects and beautify to the captured image.
    private func applyPostProcessing(_ image: NSImage) -> NSImage {
        var result = image
        if let view = overlayView, view.effectsActive {
            result = ImageEffects.apply(to: result, config: view.effectsConfig)
        }
        if let view = overlayView, view.beautifyEnabled {
            result = BeautifyRenderer.render(image: result, config: view.beautifyConfig)
        }
        return result
    }
}

// MARK: - OverlayViewDelegate

extension DetachedEditorWindowController: OverlayViewDelegate {
    func overlayViewDidFinishSelection(_ rect: NSRect) {}
    func overlayViewSelectionDidChange(_ rect: NSRect) {}
    func overlayViewDidBeginSelection() {}
    func overlayViewRemoteSelectionDidChange(_ rect: NSRect) {}
    func overlayViewRemoteSelectionDidFinish(_ rect: NSRect) {}
    func overlayViewDidCancel() { window?.performClose(nil) }

    func overlayViewDidConfirm() {
        guard let raw = overlayView?.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        let annotationData = currentAnnotationData()
        ImageEncoder.copyToClipboard(image)
        playCopySound()
        autoSaveToHistoryIfNeeded(compositedImage: image, annotationData: annotationData)
        screenshotAppIntegration()?.showFloatingThumbnail(image: image, annotationData: annotationData, historyEntryID: historyEntryID, captureScreenRect: nil)
    }

    func overlayViewDidRequestSave() {
        switch SaveActionPreference.current {
        case .saveToFolder:
            overlayViewDidRequestFileSave()
        case .askWhereToSave:
            overlayViewDidRequestSaveAs()
        }
    }

    func overlayViewDidRequestSaveAs() {
        guard let view = overlayView,
              let raw = view.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        ImageSaveService.showSavePanel(for: image, sheetWindow: window) { [weak self] success in
            if success {
                self?.playCopySound()
                self?.autoSaveToHistoryIfNeeded(compositedImage: image)
            }
        }
    }

    func overlayViewDidRequestPin() {
        guard let raw = overlayView?.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        playCopySound()
        screenshotAppIntegration()?.showPin(image: image, screenRect: nil)
        autoSaveToHistoryIfNeeded(compositedImage: image)
    }

    func overlayViewDidRequestOCR() {
        guard let view = overlayView else { return }
        if view.scanRecognition.isRunning {
            appLog("Editor OCR: ignored repeat request while recognition is in progress", level: .info)
            return
        }
        let generation = view.scanRecognition.begin()
        guard let image = view.captureSelectedRegion(),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            appLog("Editor OCR: failed to prepare selection image", level: .warning)
            view.showOverlayError("Failed to process image")
            return
        }
        view.setOverlayStatus(L("Recognizing text..."))
        view.scanRecognition.task = VisionOCR.performTextAndQRCodeRecognition(cgImage: cgImage) { [weak self, weak view] result in
            guard let self, let view, view.scanRecognition.isCurrent(generation) else { return }
            view.scanRecognition.finish(generation)
            view.setOverlayStatus(nil)
            if let error = result.error {
                appLog("Editor OCR: failed (\(error.localizedDescription))", level: .warning)
                view.showOverlayError("OCR failed: \(error.localizedDescription)")
                return
            }
            // OCR & QR action: 0 = window + copy, 1 = window only, 2 = copy only.
            let action = UserDefaults.standard.integer(forKey: "ocrAction")
            if (action == 0 || action == 2) && !result.copyText.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.copyText, forType: .string)
            }
            if action == 0 || action == 1 {
                self.ocrController?.close()
                let ocr = OCRResultController(text: result.text, image: image, qrCodes: result.qrCodes)
                ocr.onClose = { [weak self, weak ocr] in
                    if self?.ocrController === ocr { self?.ocrController = nil }
                }
                self.ocrController = ocr
                ocr.show()
            }
        }
    }

    func overlayViewDidRequestQuickSave() {
        guard let view = overlayView,
              let raw = view.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)

        // quickCaptureMode: 0=save, 1=copy, 2=both, 3=do nothing (thumbnail only)
        let mode = UserDefaults.standard.object(forKey: "quickCaptureMode") as? Int ?? 1

        if mode == 1 || mode == 2 {
            ImageEncoder.copyToClipboard(image)
        }
        if mode == 0 || mode == 2 {
            ImageSaveService.saveToConfiguredFolder(image, sheetWindow: window)
        }
        let annotationData = currentAnnotationData()
        playCopySound()
        autoSaveToHistoryIfNeeded(compositedImage: image, annotationData: annotationData)
        screenshotAppIntegration()?.showFloatingThumbnail(image: image, annotationData: annotationData, historyEntryID: historyEntryID, captureScreenRect: nil)
    }

    func overlayViewDidRequestFileSave() {
        guard let raw = overlayView?.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        ImageSaveService.saveToConfiguredFolder(image, sheetWindow: window) { [weak self] success in
            if success {
                self?.playCopySound()
                self?.autoSaveToHistoryIfNeeded(compositedImage: image)
            }
        }
    }

    /// Ensure the current editor content is in screenshot history.
    /// Creates a history entry if one doesn't exist yet, and shows the Done button.
    private func ensureInHistory(compositedImage: NSImage, annotationData: CaptureAnnotationData? = nil) {
        guard historyEntryID == nil, overlayView != nil else { return }
        let data = annotationData ?? currentAnnotationData()
        // Use the id `add` returns. `entries.first` is the *oldest* entry, so the
        // editor used to link its Done button to an unrelated capture.
        historyEntryID = ScreenshotHistory.shared.add(
            image: compositedImage,
            rawImage: data?.rawImage,
            annotations: data?.annotations,
            editState: data?.editState)
        if historyEntryID != nil {
            topBar?.onDone = { [weak self] in self?.commitToHistory() }
            refreshDoneButtonVisibility()
        }
    }
    func overlayViewDidRequestUpload() {
        #if !OFFLINE
        guard let raw = overlayView?.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        playCopySound()
        screenshotAppIntegration()?.uploadImage(image)
        autoSaveToHistoryIfNeeded(compositedImage: image)
        #endif
    }

    func overlayViewDidRequestShare(anchorView: NSView?) {
        guard let raw = overlayView?.captureSelectedRegion() else { return }
        let image = applyPostProcessing(raw)
        guard let imageData = ImageEncoder.encode(image) else { return }
        let tempURL = TmpScratchDirectory.makeURL(filename: FilenameFormatter.defaultImageFilename())
        try? imageData.write(to: tempURL)

        let picker = NSSharingServicePicker(items: [tempURL])
        if let anchor = anchorView {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minX)
        } else if let view = overlayView {
            picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
        }
        autoSaveToHistoryIfNeeded(compositedImage: image)
    }

    @available(macOS 14.0, *)
    func overlayViewDidRequestRemoveBackground() {
        guard let image = overlayView?.captureSelectedRegion(),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
                guard let result = request.results?.first else { return }
                let mask = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
                let orig = CIImage(cgImage: cgImage)
                guard let filter = CIFilter(name: "CIBlendWithMask") else { return }
                filter.setValue(orig, forKey: kCIInputImageKey)
                filter.setValue(CIImage(cvPixelBuffer: mask), forKey: kCIInputMaskImageKey)
                filter.setValue(CIImage(color: .clear).cropped(to: orig.extent), forKey: kCIInputBackgroundImageKey)
                guard let out = filter.outputImage,
                      let cg = CIContext().createCGImage(out, from: out.extent) else { return }
                DispatchQueue.main.async {
                    let finalImage = NSImage(cgImage: cg, size: image.size)
                    ImageEncoder.copyToClipboard(finalImage)
                    self.playCopySound()
                    screenshotAppIntegration()?.showFloatingThumbnail(image: finalImage, annotationData: nil, historyEntryID: nil, captureScreenRect: nil)
                }
            } catch {}
        }
    }

    func overlayViewDidRequestEnterRecordingMode() {}
    func overlayViewDidRequestStartRecording(rect: NSRect) {}
    func overlayViewDidRequestStopRecording() {}
    func overlayViewDidRequestDetach() {}
    func overlayViewDidRequestScrollCapture(rect: NSRect) {}
    func overlayViewDidRequestStopScrollCapture() {}
    func overlayViewDidRequestToggleAutoScroll() {}
    func overlayViewDidRequestAccessibilityPermission() {}
    func overlayViewDidRequestInputMonitoringPermission() {}
    func overlayViewDidChangeWindowSnapState() {}  // Not applicable in editor mode

    func overlayViewDidRequestAddCapture() {
        guard let editorWindow = window else { return }

        // Hide editor window while capturing
        editorWindow.orderOut(nil)

        ScreenCaptureManager.captureAllScreens { [weak self] captures in
            guard let self = self else { return }
            guard !captures.isEmpty else {
                AppWindowPresentation.bringToFront(editorWindow)
                return
            }

            let handler = AddCaptureOverlayHandler()
            handler.onCapture = { [weak self] image in
                guard let self = self else { return }
                self.addCapturedImage(image)
                self.addCaptureHandler = nil
            }
            handler.onCancel = { [weak self] in
                if let window = self?.window {
                    AppWindowPresentation.bringToFront(window)
                } else {
                    AppWindowPresentation.activateApplication()
                }
                self?.addCaptureHandler = nil
            }
            self.addCaptureHandler = handler

            AppWindowPresentation.activateApplication()
            for capture in captures {
                let controller = OverlayWindowController(capture: capture)
                controller.overlayDelegate = handler
                controller.setAutoConfirmMode()  // no toolbars, auto-confirm on selection
                controller.showOverlay()
                handler.overlayControllers.append(controller)
            }
        }
    }

    private func addCapturedImage(_ image: NSImage) {
        guard let view = overlayView else { return }

        view.addCaptureImage(image)

        // Update top bar size label
        if let cg = view.screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            topBar?.updateSizeLabel(width: cg.width, height: cg.height)
        }

        if let window {
            AppWindowPresentation.bringToFront(window)
        } else {
            AppWindowPresentation.activateApplication()
        }
        window?.makeFirstResponder(view)
    }

    private func playCopySound() {
        let enabled = UserDefaults.standard.object(forKey: "playCopySound") as? Bool ?? true
        guard enabled else { return }
        ScreenshotSounds.playCapture()
        
    }
}

// MARK: - Add Capture Overlay Handler

/// Lightweight delegate that handles the temporary overlay lifecycle during "Add Capture".
/// Captures the selected region and returns it to the editor controller.
@MainActor
private class AddCaptureOverlayHandler: NSObject, OverlayWindowControllerDelegate {

    var overlayControllers: [OverlayWindowController] = []
    var onCapture: ((NSImage) -> Void)?
    var onCancel: (() -> Void)?

    private func dismissOverlays() {
        for controller in overlayControllers {
            controller.dismiss()
        }
        overlayControllers.removeAll()
    }

    func overlayDidCancel(_ controller: OverlayWindowController) {
        dismissOverlays()
        onCancel?()
    }

    func overlayDidConfirm(_ controller: OverlayWindowController, capturedImage: NSImage?, annotationData: CaptureAnnotationData?) {
        let image = capturedImage ?? overlayCrossScreenImage(controller)
        dismissOverlays()
        if let image = image {
            onCapture?(image)
        } else {
            onCancel?()
        }
    }

    func overlayDidRequestPin(_ controller: OverlayWindowController, image: NSImage, annotationData: CaptureAnnotationData?, screenRect: NSRect?) {
        dismissOverlays()
        onCapture?(image)
    }
    func overlayDidRequestOCR(_ controller: OverlayWindowController, result: OCRScanResult, image: NSImage?) {}
    func overlayDidRequestUpload(_ controller: OverlayWindowController, image: NSImage, annotationData: CaptureAnnotationData?) {}
    func overlayDidRequestStartRecording(_ controller: OverlayWindowController, rect: NSRect, screen: NSScreen) {}
    func overlayDidRequestStopRecording(_ controller: OverlayWindowController) {}
    func overlayDidRequestScrollCapture(_ controller: OverlayWindowController, rect: NSRect, screen: NSScreen) {}
    func overlayDidRequestStopScrollCapture(_ controller: OverlayWindowController) {}
    func overlayDidRequestToggleAutoScroll(_ controller: OverlayWindowController) {}
    func overlayDidRequestAccessibilityPermission(_ controller: OverlayWindowController) {}
    func overlayDidRequestInputMonitoringPermission(_ controller: OverlayWindowController) {}
    func overlayDidBeginSelection(_ controller: OverlayWindowController) {
        // Clear selections on other overlays
        for other in overlayControllers where other !== controller {
            other.clearSelection()
            other.setRemoteSelection(.zero)
        }
    }
    func overlayDidChangeSelection(_ controller: OverlayWindowController, globalRect: NSRect) {
        for other in overlayControllers where other !== controller {
            let otherOrigin = other.screen.frame.origin
            let localRect = NSRect(x: globalRect.origin.x - otherOrigin.x,
                                   y: globalRect.origin.y - otherOrigin.y,
                                   width: globalRect.width, height: globalRect.height)
            let clipped = localRect.intersection(NSRect(origin: .zero, size: other.screen.frame.size))
            other.setRemoteSelection(clipped.isEmpty ? .zero : clipped, fullRect: localRect)
        }
    }
    func overlayDidRemoteResizeSelection(_ controller: OverlayWindowController, globalRect: NSRect) {}
    func overlayDidFinishRemoteResize(_ controller: OverlayWindowController, globalRect: NSRect) {}

    func overlayCrossScreenImage(_ controller: OverlayWindowController) -> NSImage? {
        let others = overlayControllers.filter { $0 !== controller && $0.remoteSelectionRect.width >= 1 }
        guard !others.isEmpty else { return nil }
        // Use AppDelegate's stitch method via direct replication (avoid tight coupling)
        let primaryOrigin = controller.screen.frame.origin
        let primarySel = controller.selectionRect
        let globalRect = NSRect(x: primarySel.origin.x + primaryOrigin.x,
                                y: primarySel.origin.y + primaryOrigin.y,
                                width: primarySel.width, height: primarySel.height)
        let scale = controller.screen.backingScaleFactor
        let pixelW = Int(globalRect.width * scale)
        let pixelH = Int(globalRect.height * scale)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cgCtx = CGContext(data: nil, width: pixelW, height: pixelH,
                                     bitsPerComponent: 8, bytesPerRow: pixelW * 4,
                                     space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        cgCtx.scaleBy(x: scale, y: scale)
        let allControllers = [controller] + others
        for c in allControllers {
            guard let screenshot = c.screenshotImage else { continue }
            let screenFrame = c.screen.frame
            let drawX = screenFrame.origin.x - globalRect.origin.x
            let drawY = screenFrame.origin.y - globalRect.origin.y
            let drawRect = NSRect(x: drawX, y: drawY, width: screenFrame.width, height: screenFrame.height)
            cgCtx.saveGState()
            cgCtx.clip(to: CGRect(x: 0, y: 0, width: globalRect.width, height: globalRect.height))
            let nsContext = NSGraphicsContext(cgContext: cgCtx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsContext
            screenshot.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            cgCtx.restoreGState()
        }
        guard let cgImage = cgCtx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: globalRect.size)
    }

    func overlayDidChangeWindowSnapState(_ controller: OverlayWindowController) {
        // Notify all other overlays to redraw (for multi-monitor setups during "Add Capture" in editor)
        for other in overlayControllers where other !== controller {
            other.triggerRedraw()
        }
    }
}
