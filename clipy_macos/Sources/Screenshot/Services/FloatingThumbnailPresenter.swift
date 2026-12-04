import AppKit
import Foundation

/// Presents macshot's `FloatingThumbnailController` in the bottom-right corner
/// with stacking, mirroring macshot's AppDelegate behavior.
///
/// macshot shows a draggable thumbnail after every capture/confirm/scroll-done:
/// it slides in from the right, auto-dismisses after a few seconds, and offers
/// hover actions (copy / save / pin / edit / share). This singleton owns the
/// active thumbnail stack and routes the actions back into clipy1's services
/// (ClipboardManager history, PinPanelController, DetachedEditorWindowController).
@MainActor
final class FloatingThumbnailPresenter {
    static let shared = FloatingThumbnailPresenter()
    private init() {}

    /// Active thumbnails, newest last. Bottom-corner thumbnails stack upward.
    private var controllers: [FloatingThumbnailController] = []
    private var ocrWindows: [OCRResultController] = []
    /// True while any floating thumbnail or thumbnail-owned OCR window is open.
    var hasActivePresentations: Bool { !controllers.isEmpty || !ocrWindows.isEmpty }

    /// Hard cap so memory stays bounded even when auto-dismiss is disabled
    /// (`thumbnailAutoDismiss = 0`). Each thumbnail holds a full-display NSImage
    /// (~30-50MB for a 4K capture), so without a cap a "never dismiss" user
    /// could accumulate unbounded memory. When the cap is hit the oldest is
    /// dismissed (mirrors replace mode's intent but keeps the recent stack).
    private static let maxStackedThumbnails = 8

    /// Show a thumbnail for a confirmed image in the screen's bottom-right corner.
    /// - Parameters:
    ///   - image: the final (composited) image to thumbnail.
    ///   - annotationData: optional editable raw image + annotations (for re-edit).
    ///   - captureScreenRect: global rect where the capture was taken; the "pin"
    ///     action uses it so the pin stays on the original spot instead of the mouse.
    func show(image: NSImage, annotationData: CaptureAnnotationData? = nil, captureScreenRect: NSRect? = nil) {
        // Honor the user pref (defaults ON, matching macshot).
        let enabled = UserDefaults.standard.object(forKey: "showFloatingThumbnail") as? Bool ?? true
        guard enabled else { return }

        // Stacking (default ON): keep prior thumbnails, stack upward.
        // Replace mode: dismiss existing first.
        let stacking = UserDefaults.standard.object(forKey: "thumbnailStacking") as? Bool ?? true
        if !stacking {
            controllers.forEach { $0.dismiss() }
            controllers.removeAll()
        }

        let screen = NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        let screenFrame = screen.visibleFrame
        let padding: CGFloat = 16
        let corner = FloatingThumbnailCorner.bottomRight
        let thumbSize = FloatingThumbnailController.currentThumbnailSize()

        // X anchored to the right edge.
        let xOrigin = screenFrame.maxX - thumbSize.width - padding

        // Newest capture occupies the bottom slot; earlier captures move up.
        let yOrigin = screenFrame.minY + padding

        let controller = FloatingThumbnailController(image: image)
        // `annotationData.rawImage` is a full-resolution capture (~30-50MB)
        // that nothing on the thumbnail consumes; retaining it pinned hundreds
        // of MB when stacking/auto-dismiss is off.
        controller.captureScreenRect = captureScreenRect
        controller.onDismiss = { [weak self, weak controller] in
            guard let self = self, let controller = controller else { return }
            self.controllers.removeAll { $0 === controller }
            self.reflow()
        }
        controller.onCopy = { [weak controller] in
            guard let img = controller?.image else { return }
            ImageEncoder.copyToClipboard(img)
        }
        controller.onSave = { [weak controller] in
            guard let img = controller?.image else { return }
            if let data = ImageEncoder.encodePNG(img) {
                _ = ScreenshotSaveService.save(pngData: data)
            }
        }
        controller.onSaveAs = { [weak controller] in
            guard let img = controller?.image else { return }
            _ = ScreenshotSaveService.save(image: img)
        }
        controller.onPin = { [weak controller] in
            guard let img = controller?.image else { return }
            // clipy1's pin (history-aware). skipIngest since it's already in history.
            // Pin at the original capture rect so it stays where the shot was taken.
            PinPanelController.shared.pin(image: img, at: controller?.captureScreenRect, skipIngest: true)
        }
        controller.onEdit = { [weak controller] in
            guard let img = controller?.image else { return }
            AppWindowPresentation.activateApplication()
            DetachedEditorWindowController.open(image: img, fromCapture: false)
        }
        controller.onOCR = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if controller.scanRecognition.isRunning {
                appLog("Thumbnail OCR: ignored repeat request while recognition is in progress", level: .info)
                return
            }
            let generation = controller.scanRecognition.begin()
            // OCR does not dismiss its thumbnail. Pause its timer until delivery;
            // explicit dismiss/replacement still cancels the request immediately.
            controller.setRecognitionInProgress(true)
            let image = controller.image
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                appLog("Thumbnail OCR: failed to prepare image", level: .warning)
                controller.showRecognitionError(L("Failed to process image"))
                return
            }
            controller.scanRecognition.task = VisionOCR.performTextAndQRCodeRecognition(cgImage: cgImage) { [weak self, weak controller] result in
                guard let self, let controller, controller.scanRecognition.isCurrent(generation) else { return }
                controller.scanRecognition.finish(generation)
                if let error = result.error {
                    appLog("Thumbnail OCR: failed (\(error.localizedDescription))", level: .warning)
                    controller.showRecognitionError(error.localizedDescription)
                    return
                }
                controller.setRecognitionInProgress(false)
                if self.ocrWindows.count >= 8 { self.ocrWindows.first?.close() }
                let window = OCRResultController(text: result.text, image: image, qrCodes: result.qrCodes)
                window.onClose = { [weak self, weak window] in
                    guard let window else { return }
                    self?.ocrWindows.removeAll { $0 === window }
                }
                self.ocrWindows.append(window)
                window.show()
            }
        }
        controller.show(at: NSPoint(x: xOrigin, y: yOrigin), corner: corner)
        controllers.append(controller)
        reflow()
        // Bounded stack: if auto-dismiss was disabled and the user keeps
        // capturing, drop the oldest (first = bottommost = oldest) so memory
        // never grows past maxStackedThumbnails full-display images. The
        // dismiss triggers onDismiss → reflow, so positions stay correct.
        while controllers.count > Self.maxStackedThumbnails {
            let oldest = controllers.removeFirst()
            oldest.dismiss()
        }
    }

    /// Hands freshly encoded PNG bytes (produced by the overlay's clipboard
    /// copy) to the thumbnail that still holds the matching image in memory,
    /// so its offload becomes a file write. Newest-first matching guards
    /// against a slow encode of capture #1 landing on capture #2's thumbnail.
    func provideEncodedPNG(_ data: Data?, for image: NSImage) {
        guard let data else { return }
        for controller in controllers.reversed() where controller.holdsImage(image) {
            controller.provideEncodedPNG(data)
            return
        }
    }

    /// Restack remaining thumbnails after one is dismissed.
    private func reflow() {
        let screen = NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        let screenFrame = screen.visibleFrame
        let padding: CGFloat = 16
        let gap: CGFloat = 8
        var y = screenFrame.minY + padding
        for (index, controller) in controllers.reversed().enumerated() {
            controller.setCompact(index != 0)
            let frame = controller.windowFrame
            let newOrigin = NSPoint(x: frame.minX, y: y)
            controller.moveTo(origin: newOrigin)
            y = frame.height + gap + y
        }
    }
}
