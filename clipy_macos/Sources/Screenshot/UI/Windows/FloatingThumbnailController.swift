import Cocoa
import QuickLookUI

enum ImageContextTransform: Int {
    case rotateLeft
    case rotateRight
    case flipHorizontal
    case flipVertical

    var title: String {
        switch self {
        case .rotateLeft: return L("Rotate Left")
        case .rotateRight: return L("Rotate Right")
        case .flipHorizontal: return L("Flip Horizontal")
        case .flipVertical: return L("Flip Vertical")
        }
    }

    var symbolName: String {
        switch self {
        case .rotateLeft: return "rotate.left"
        case .rotateRight: return "rotate.right"
        case .flipHorizontal: return "flip.horizontal"
        case .flipVertical: return "flip.vertical"
        }
    }
}

extension NSImage {
    func macshotTransformed(_ transform: ImageContextTransform) -> NSImage? {
        guard size.width > 0, size.height > 0 else { return nil }

        let sourceSize = size
        let outputSize: NSSize
        switch transform {
        case .rotateLeft, .rotateRight:
            outputSize = NSSize(width: sourceSize.height, height: sourceSize.width)
        case .flipHorizontal, .flipVertical:
            outputSize = sourceSize
        }

        return NSImage(size: outputSize, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.interpolationQuality = .high

            switch transform {
            case .rotateLeft:
                context.translateBy(x: sourceSize.height, y: 0)
                context.rotate(by: .pi / 2)
            case .rotateRight:
                context.translateBy(x: 0, y: sourceSize.width)
                context.rotate(by: -.pi / 2)
            case .flipHorizontal:
                context.translateBy(x: sourceSize.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            case .flipVertical:
                context.translateBy(x: 0, y: sourceSize.height)
                context.scaleBy(x: 1, y: -1)
            }

            self.draw(
                in: NSRect(origin: .zero, size: sourceSize),
                from: .zero,
                operation: .copy,
                fraction: 1.0
            )
            return true
        }
    }
}

enum ImageContextMenu {
    static func item(
        title: String,
        symbolName: String?,
        action: Selector?,
        target: AnyObject?,
        keyEquivalent: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = target
        if let symbolName,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            item.image = image
        }
        return item
    }

    static func addTransformItems(
        to menu: NSMenu,
        target: AnyObject,
        action: Selector,
        representedObject: Any? = nil
    ) {
        for transform in [ImageContextTransform.rotateLeft, .rotateRight, .flipHorizontal, .flipVertical] {
            let item = item(
                title: transform.title,
                symbolName: transform.symbolName,
                action: action,
                target: target
            )
            item.tag = transform.rawValue
            item.representedObject = representedObject
            menu.addItem(item)
        }
    }

    static func openWithItem(fileURL: URL, target: AnyObject, action: Selector) -> NSMenuItem {
        let root = item(title: L("Open With"), symbolName: "arrow.up.right.square", action: nil, target: nil)
        let submenu = NSMenu()
        let appURLs = orderedApplicationURLs(for: fileURL)
        if appURLs.isEmpty {
            let empty = NSMenuItem(title: L("No Apps Available"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for appURL in appURLs {
                let appItem = NSMenuItem(title: applicationDisplayName(for: appURL), action: action, keyEquivalent: "")
                appItem.target = target
                appItem.representedObject = appURL
                appItem.image = NSWorkspace.shared.icon(forFile: appURL.path)
                appItem.image?.size = NSSize(width: 16, height: 16)
                submenu.addItem(appItem)
            }
        }
        root.submenu = submenu
        return root
    }

    static func shareItem(fileURL: URL, target: AnyObject, action: Selector) -> NSMenuItem {
        let root = item(title: L("Share"), symbolName: "square.and.arrow.up", action: nil, target: nil)
        let submenu = NSMenu()
        let services = NSSharingService.sharingServices(forItems: [fileURL])
        if services.isEmpty {
            let empty = NSMenuItem(title: L("No Share Services"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for service in services {
                let serviceItem = NSMenuItem(title: service.title, action: action, keyEquivalent: "")
                serviceItem.target = target
                serviceItem.representedObject = service
                serviceItem.image = service.image
                serviceItem.image?.size = NSSize(width: 16, height: 16)
                submenu.addItem(serviceItem)
            }
        }
        root.submenu = submenu
        return root
    }

    private static func orderedApplicationURLs(for fileURL: URL) -> [URL] {
        var result: [URL] = []
        if let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: fileURL) {
            result.append(defaultApp)
        }
        for appURL in NSWorkspace.shared.urlsForApplications(toOpen: fileURL) {
            if !result.contains(appURL) {
                result.append(appURL)
            }
        }
        return result
    }

    private static func applicationDisplayName(for appURL: URL) -> String {
        if let bundle = Bundle(url: appURL) {
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !name.isEmpty {
                return name
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
        }
        return appURL.deletingPathExtension().lastPathComponent
    }
}

enum FloatingThumbnailCorner: String {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft

    var isLeft: Bool {
        self == .bottomLeft || self == .topLeft
    }

    var isTop: Bool {
        self == .topLeft || self == .topRight
    }
}

private enum ThumbnailDismissGesture {
    case mouseDrag
    case scroll
}

@MainActor
class FloatingThumbnailController: NSObject, NSDraggingSource, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    private var window: NSPanel?
    private var dismissTask: DispatchWorkItem?
    let scanRecognition = ScreenshotOCRTaskOwner()
    private var recognitionInProgress = false

    func setRecognitionInProgress(_ active: Bool) {
        recognitionInProgress = active
        if active { pauseAutoDismiss() }
        else if window != nil { scheduleAutoDismiss() }
    }

    func showRecognitionError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = L("OCR failed")
        alert.informativeText = message
        alert.alertStyle = .warning
        if let window {
            let generation = scanRecognition.generation
            alert.beginSheetModal(for: window) { [weak self] _ in
                guard let self, self.scanRecognition.isCurrent(generation) else { return }
                self.setRecognitionInProgress(false)
            }
        } else {
            setRecognitionInProgress(false)
        }
    }
    /// Full-resolution image, dropped once `offloadedImageURL` is written.
    private var inMemoryImage: NSImage?
    /// Backing file for the full-resolution image. A 4K capture is 30-50MB in
    /// memory and the panel only ever draws a 240x160 thumbnail, so stacked
    /// thumbnails used to pin hundreds of MB for the lifetime of the stack.
    private var offloadedImageURL: URL?
    /// PNG bytes handed over from the overlay's clipboard encode, so the
    /// offload below is a file write instead of a full-image re-encode.
    /// Invalidated whenever the displayed image is replaced.
    private var encodedPngData: Data?
    /// Delayed start of `offloadFullImage` — gives the clipboard encode's
    /// completion (a few hundred ms) a chance to deliver `encodedPngData`
    /// before a redundant encode begins.
    private var offloadWorkItem: DispatchWorkItem?
    /// Small copy actually rendered by the panel.
    private var previewImage: NSImage
    private let capturedAt = Date()

    /// Full-resolution image for copy / save / pin / edit / drag. Read back from
    /// disk when it has been offloaded; falls back to the preview only if that
    /// read fails, so an action never silently produces nothing.
    private(set) var image: NSImage {
        get {
            if let inMemoryImage { return inMemoryImage }
            if let offloadedImageURL, let restored = NSImage(contentsOf: offloadedImageURL) {
                return restored
            }
            return previewImage
        }
        set {
            scanRecognition.cancel()
            setRecognitionInProgress(false)
            inMemoryImage = newValue
            offloadedImageURL = nil
            encodedPngData = nil
            previewImage = Self.previewCopy(of: newValue)
        }
    }
    private var thumbnailView: ThumbnailView?
    private var corner: FloatingThumbnailCorner = .bottomRight
    /// History entry ID — used to match and update the thumbnail when the editor saves.
    var historyEntryID: String?
    /// Global screen rect where the capture was taken, so the "pin" action from
    /// this thumbnail lands on the original spot instead of jumping to the mouse.
    var captureScreenRect: NSRect?
    /// The intended final frame — used instead of window.frame to avoid reading
    /// intermediate positions during slide-in or reflow animations.
    private var targetFrame: NSRect = .zero
    private var dismissDragStartFrame: NSRect?
    private var isInteractiveDismissActive = false
    private var isScrollDismissHostActive = false
    private var quickLookURL: URL?
    var onDismiss: (() -> Void)?

    // Action callbacks
    var onCopy:     (() -> Void)?
    var onSave:     (() -> Void)?
    var onSaveAs:   (() -> Void)?
    var onPin:      (() -> Void)?
    var onEdit:     (() -> Void)?
    #if !OFFLINE
    var onUpload:   (() -> Void)?
    #endif
    var onDelete:   (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onSaveAll:  (() -> Void)?
    var onTransform: ((NSImage) -> Void)?
    var onOCR: (() -> Void)?

    init(image: NSImage) {
        self.inMemoryImage = image
        self.previewImage = Self.previewCopy(of: image)
        super.init()
    }

    static func currentThumbnailSize() -> NSSize {
        let scale = CGFloat(UserDefaults.standard.object(forKey: "thumbnailScale") as? Double ?? 1.0)
        // V3 card: 268pt wide, 150pt image + 6pt inset + 32pt name/size footer.
        return NSSize(width: round(268 * scale), height: round(188 * scale))
    }

    /// Downsamples for on-screen display. Sized at 2x the largest thumbnail the
    /// preference allows so it still looks sharp on Retina. Draws the CGImage
    /// straight into a smaller CGContext — the previous full-size PNG encode
    /// round-trip pinned three more copies of a 4K capture at once.
    private static func previewCopy(of image: NSImage) -> NSImage {
        let maxEdge = 720
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              max(cg.width, cg.height) > maxEdge else {
            return image
        }
        let scale = min(
            CGFloat(maxEdge) / CGFloat(cg.width),
            CGFloat(maxEdge) / CGFloat(cg.height))
        let width = max(1, Int((CGFloat(cg.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(cg.height) * scale).rounded()))
        guard let space = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let downsampled = ctx.makeImage() else { return image }
        return NSImage(cgImage: downsampled, size: NSSize(width: downsampled.width, height: downsampled.height))
    }

    /// Whether this thumbnail still holds `image` in memory (identity check —
    /// once offloaded to disk the encoded bytes are no longer useful to it).
    func holdsImage(_ image: NSImage) -> Bool {
        inMemoryImage === image
    }

    /// Receives PNG bytes encoded by the overlay's clipboard copy so the
    /// offload skips its own encode. If the delayed offload has not started
    /// yet this performs it immediately — writing existing bytes is free.
    func provideEncodedPNG(_ data: Data) {
        encodedPngData = data
        guard inMemoryImage != nil else { return }
        offloadFullImage()
    }

    /// Writes the full-resolution image to the scratch directory and releases it
    /// from memory. Encoding happens off the main thread.
    private func offloadFullImage() {
        guard let full = inMemoryImage else { return }
        offloadWorkItem?.cancel()
        offloadWorkItem = nil
        let url = TmpScratchDirectory.makeURL(filename: "thumb-\(UUID().uuidString).png")
        let preencoded = encodedPngData
        DispatchQueue.global(qos: .utility).async { [weak self] in
            autoreleasepool {
                let written: Bool
                if let preencoded {
                    written = (try? preencoded.write(to: url, options: .atomic)) != nil
                } else {
                    written = autoreleasepool { () -> Bool in
                        guard let data = ImageEncoder.encode(full) else { return false }
                        return (try? data.write(to: url, options: .atomic)) != nil
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        if written { try? FileManager.default.removeItem(at: url) }
                        return
                    }
                    if written {
                        if self.inMemoryImage === full {
                            self.offloadedImageURL = url
                            self.inMemoryImage = nil
                        } else {
                            // The image was replaced mid-offload; its own offload
                            // owns the state now, drop this orphan file.
                            try? FileManager.default.removeItem(at: url)
                        }
                    } else if self.inMemoryImage === full {
                        // Offload failed: do not pin the full-resolution image
                        // until dismiss — `image` falls back to the preview and
                        // the capture is already in history and on the pasteboard.
                        self.inMemoryImage = nil
                        appLog("Screenshot: thumbnail offload failed; dropped in-memory image", level: .warning)
                    }
                    // The offload encode re-populated the encoder's CIContext
                    // after the teardown-time reclaim; arm the second pass.
                    MemoryFootprintReclaimer.scheduleDelayedReclaim()
                }
            }
        }
    }

    /// Defers the offload slightly: the overlay-confirm path hands over the
    /// clipboard encode's PNG bytes within a few hundred milliseconds, and a
    /// write-only offload saves a full-image encode on the peak.
    private func scheduleOffload() {
        offloadWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.offloadFullImage() }
        offloadWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    // MARK: - Show

    func show(at origin: NSPoint, corner: FloatingThumbnailCorner) {
        self.corner = corner
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let screenFrame = screen.visibleFrame

        // Fit image within max bounds preserving aspect ratio, then enforce
        // a minimum window size so hover buttons always fit (letterbox if needed).
        let padding: CGFloat = 16
        guard image.size.width > 0 && image.size.height > 0 else { return }

        // Fixed thumbnail size scaled by user preference (default 1.0 = 240x160)
        let thumbSize = Self.currentThumbnailSize()

        // Clamp so the thumbnail always fits within the visible screen.
        let clampedX = min(origin.x, screenFrame.maxX - thumbSize.width - padding)
        let finalX = max(screenFrame.minX + padding, clampedX)
        let clampedY = min(origin.y, screenFrame.maxY - thumbSize.height - padding)
        let finalY   = max(screenFrame.minY + padding, clampedY)

        let startX = corner.isLeft ? screenFrame.minX - thumbSize.width - 10 : screenFrame.maxX + 10

        let panel = NSPanel(
            contentRect: NSRect(x: startX, y: finalY, width: thumbSize.width, height: thumbSize.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.acceptsMouseMovedEvents = true

        let view = ThumbnailView(image: previewImage, thumbSize: thumbSize,
                                 caption: caption(for: image))
        view.frame = NSRect(origin: .zero, size: thumbSize)
        view.autoresizingMask = [.width, .height]
        view.dismissesTowardLeft = corner.isLeft

        view.onDragStarted = { [weak self] event in self?.startDrag(event: event) }
        view.onDismissDragStarted = { [weak self] kind in self?.beginDismissDrag(kind: kind) }
        view.onDismissDragChanged = { [weak self] offset in self?.updateDismissDrag(offset: offset) }
        view.onDismissDragEnded = { [weak self] offset in self?.endDismissDrag(offset: offset) }
        view.onDismissDragCancelled = { [weak self] in self?.cancelDismissDrag() }
        view.onContextMenu = { [weak self] event, view in self?.showContextMenu(event: event, in: view) }
        view.onClose    = { [weak self] in self?.dismiss() }
        view.onCopy     = { [weak self] in self?.onCopy?();     self?.dismiss() }
        view.onSave     = { [weak self] in self?.onSave?();     self?.dismiss() }
        view.onPin      = { [weak self] in self?.onPin?();      self?.dismiss() }
        view.onEdit     = { [weak self] in self?.onEdit?();     self?.dismiss() }
        #if !OFFLINE
        view.onUpload   = { [weak self] in self?.onUpload?();   self?.dismiss() }
        #endif
        view.onDelete   = { [weak self] in self?.onDelete?();   self?.dismiss() }
        view.onCloseAll = { [weak self] in self?.onCloseAll?() }
        view.onSaveAll  = { [weak self] in self?.onSaveAll?() }
        view.onHoverEnter = { [weak self] in self?.pauseAutoDismiss() }
        view.onHoverExit  = { [weak self] in self?.scheduleAutoDismiss() }

        panel.contentView = view
        self.window = panel
        self.thumbnailView = view

        let finalFrame = NSRect(x: finalX, y: finalY, width: thumbSize.width, height: thumbSize.height)
        targetFrame = finalFrame

        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(finalFrame, display: true)
        })

        scheduleAutoDismiss()
        scheduleOffload()
    }

    private func pauseAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
    }

    private func scheduleAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        guard !recognitionInProgress else { return }
        let seconds = UserDefaults.standard.object(forKey: "thumbnailAutoDismiss") as? Int ?? 5
        guard seconds > 0 else { return }
        let task = DispatchWorkItem { [weak self] in self?.animateOut() }
        dismissTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(seconds), execute: task)
    }

    func dismiss() {
        scanRecognition.cancel()
        recognitionInProgress = false
        dismissTask?.cancel()
        dismissTask = nil
        offloadWorkItem?.cancel()
        offloadWorkItem = nil
        encodedPngData = nil
        isInteractiveDismissActive = false
        isScrollDismissHostActive = false
        dismissDragStartFrame = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        thumbnailView = nil
        if let offloadedImageURL {
            try? FileManager.default.removeItem(at: offloadedImageURL)
            self.offloadedImageURL = nil
        }
        inMemoryImage = nil
        onDismiss?()
        onDismiss = nil
    }

    var windowFrame: NSRect { targetFrame }

    /// The CGWindowID of the thumbnail panel, used for ScreenCaptureKit exclusion.
    var windowNumber: CGWindowID? {
        guard let w = window else { return nil }
        return CGWindowID(w.windowNumber)
    }

    func hideWindow() { window?.orderOut(nil) }
    func showWindow() { window?.orderFrontRegardless() }

    /// Update the displayed image (e.g. after editor saves new annotations).
    /// `annotationData` is intentionally NOT retained: its `rawImage` is a
    /// full-resolution capture (~30-50MB) and nothing on the thumbnail reads
    /// it — the editor opens with just the composited image.
    func updateImage(_ newImage: NSImage, annotationData: CaptureAnnotationData? = nil) {
        image = newImage
        thumbnailView?.updateImage(previewImage, caption: caption(for: newImage))
        offloadFullImage()
    }

    private func caption(for image: NSImage) -> String {
        let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let dimensions = pixels.map { "\($0.width) × \($0.height)" } ?? ""
        let formatter = DateFormatter()
        formatter.dateFormat = "HH.mm.ss"
        return "\(L("Screenshot")) \(formatter.string(from: capturedAt)) · \(dimensions)"
    }

    private func makeCurrentImageFileURL() -> URL? {
        guard let encodedData = ImageEncoder.encode(image) else { return nil }
        let url = TmpScratchDirectory.makeURL(filename: FilenameFormatter.defaultImageFilename())
        do {
            try encodedData.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    private func showContextMenu(event: NSEvent, in view: NSView) {
        let menu = NSMenu()

        let copyItem = ImageContextMenu.item(title: L("Copy"), symbolName: "doc.on.doc", action: #selector(contextCopy), target: self, keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        menu.addItem(copyItem)

        menu.addItem(ImageContextMenu.item(title: L("Save"), symbolName: "square.and.arrow.down", action: #selector(contextSave), target: self))
        menu.addItem(ImageContextMenu.item(title: L("Save As..."), symbolName: "square.and.arrow.down.on.square", action: #selector(contextSaveAs), target: self))

        menu.addItem(NSMenuItem.separator())

        menu.addItem(ImageContextMenu.item(title: L("Open in Editor"), symbolName: "pencil", action: #selector(contextOpenEditor), target: self, keyEquivalent: "e"))
        menu.addItem(ImageContextMenu.item(title: L("Pin to Screen"), symbolName: "pin.fill", action: #selector(contextPin), target: self))
        #if !OFFLINE
        menu.addItem(ImageContextMenu.item(title: L("Upload"), symbolName: "icloud.and.arrow.up", action: #selector(contextUpload), target: self))
        #endif
        let quickLookItem = ImageContextMenu.item(title: L("Quick Look"), symbolName: "eye", action: #selector(contextQuickLook), target: self, keyEquivalent: " ")
        quickLookItem.keyEquivalentModifierMask = []
        menu.addItem(quickLookItem)
        menu.addItem(ImageContextMenu.item(title: L("Run OCR & QR"), symbolName: "text.viewfinder", action: #selector(contextOCR), target: self))

        menu.addItem(NSMenuItem.separator())
        ImageContextMenu.addTransformItems(to: menu, target: self, action: #selector(contextTransform(_:)))

        if let fileURL = makeCurrentImageFileURL() {
            menu.addItem(NSMenuItem.separator())
            menu.addItem(ImageContextMenu.openWithItem(fileURL: fileURL, target: self, action: #selector(contextOpenWith(_:))))
            menu.addItem(ImageContextMenu.shareItem(fileURL: fileURL, target: self, action: #selector(contextShare(_:))))
        }

        menu.addItem(NSMenuItem.separator())
        let deleteItem = ImageContextMenu.item(title: L("Delete"), symbolName: "trash", action: #selector(contextDelete), target: self, keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = []
        menu.addItem(deleteItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(ImageContextMenu.item(title: L("Close All"), symbolName: "xmark.circle", action: #selector(contextCloseAll), target: self))
        menu.addItem(ImageContextMenu.item(title: L("Save All to Folder…"), symbolName: "folder", action: #selector(contextSaveAll), target: self))

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func contextCopy() { onCopy?(); dismiss() }
    @objc private func contextSave() { onSave?(); dismiss() }
    @objc private func contextSaveAs() { onSaveAs?(); dismiss() }
    @objc private func contextPin() { onPin?(); dismiss() }
    #if !OFFLINE
    @objc private func contextUpload() { onUpload?(); dismiss() }
    #endif
    @objc private func contextOpenEditor() { onEdit?(); dismiss() }
    @objc private func contextDelete() { onDelete?(); dismiss() }
    @objc private func contextCloseAll() { onCloseAll?() }
    @objc private func contextSaveAll() { onSaveAll?() }
    @objc private func contextOCR() { onOCR?() }

    @objc private func contextTransform(_ sender: NSMenuItem) {
        guard let transform = ImageContextTransform(rawValue: sender.tag),
              let transformed = image.macshotTransformed(transform) else { return }
        updateImage(transformed)
        onTransform?(transformed)
    }

    @objc private func contextQuickLook() {
        quickLookURL = makeCurrentImageFileURL()
        guard quickLookURL != nil, let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        AppWindowPresentation.bringToFront(panel)
    }

    @objc private func contextOpenWith(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL,
              let fileURL = makeCurrentImageFileURL() else { return }
        NSWorkspace.shared.open(
            [fileURL],
            withApplicationAt: appURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    @objc private func contextShare(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? NSSharingService,
              let fileURL = makeCurrentImageFileURL() else { return }
        service.perform(withItems: [fileURL])
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { quickLookURL == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookURL as NSURL?
    }

    /// Animate this thumbnail to a new Y position (used when a lower thumbnail is dismissed).
    func moveTo(origin: NSPoint) {
        guard let window = window else { return }
        guard !isInteractiveDismissActive else { return }
        guard targetFrame.origin != origin else { return }
        let newFrame = NSRect(x: origin.x, y: origin.y, width: targetFrame.width, height: targetFrame.height)
        targetFrame = newFrame
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(newFrame, display: true)
        }
    }

    #if CLIPY_CORE_TESTS
    func showHoverForSnapshot() { thumbnailView?.showHoverForSnapshot() }
    #endif

    /// Earlier captures use a compact card; expanding restores the same
    /// controller, backing image, drag gestures and context menu.
    func setCompact(_ compact: Bool) {
        guard let window, let view = thumbnailView, !isInteractiveDismissActive,
              view.isCompact != compact else { return }
        let full = Self.currentThumbnailSize()
        let size = NSSize(width: full.width, height: compact ? 64 : full.height)
        view.setCompact(compact, size: size)
        targetFrame.size = size
        // Override any in-flight slide-in animation as well as the model frame.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(targetFrame, display: true)
        }
    }

    private func animateOut() {
        guard let window = window else { return }
        isInteractiveDismissActive = true
        if isScrollDismissHostActive {
            animateScrollDismissHostOut()
            return
        }

        let frame = window.frame
        let offscreenX = offscreenX(for: frame)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.4
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().setFrame(
                NSRect(x: offscreenX, y: frame.minY, width: frame.width, height: frame.height),
                display: true
            )
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                self.dismiss()
            }
        })
    }

    private var dismissDirection: CGFloat {
        corner.isLeft ? -1 : 1
    }

    private func visibleScreenFrame(for frame: NSRect) -> NSRect {
        if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) || $0.frame.intersects(frame) }) {
            return screen.visibleFrame
        }
        return (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
    }

    private func offscreenX(for frame: NSRect) -> CGFloat {
        let screenFrame = visibleScreenFrame(for: frame)
        return corner.isLeft ? screenFrame.minX - frame.width - 10 : screenFrame.maxX + 10
    }

    private func dismissCompletionThreshold(for frame: NSRect) -> CGFloat {
        min(max(frame.width * 0.05, 8), 16)
    }

    private func dismissProgressDistance(for frame: NSRect) -> CGFloat {
        dismissCompletionThreshold(for: frame) * 1.4
    }

    private func beginDismissDrag(kind: ThumbnailDismissGesture) {
        guard let window = window else { return }
        dismissTask?.cancel()
        dismissTask = nil
        isInteractiveDismissActive = true

        if dismissDragStartFrame == nil {
            let currentFrame = window.frame
            dismissDragStartFrame = currentFrame
            window.setFrame(currentFrame, display: true, animate: false)
        }

        if kind == .scroll {
            prepareScrollDismissHost()
        }
    }

    private func updateDismissDrag(offset: CGFloat) {
        guard let window = window else { return }
        if dismissDragStartFrame == nil {
            beginDismissDrag(kind: .mouseDrag)
        }
        let startFrame = dismissDragStartFrame ?? window.frame
        let clampedOffset = max(0, offset)
        let progress = min(1, clampedOffset / dismissProgressDistance(for: startFrame))

        if isScrollDismissHostActive {
            thumbnailView?.dismissContentOffsetX = clampedOffset * dismissDirection
            window.alphaValue = 1 - progress * 0.45
            return
        }

        let frame = NSRect(
            x: startFrame.minX + clampedOffset * dismissDirection,
            y: startFrame.minY,
            width: startFrame.width,
            height: startFrame.height
        )
        window.setFrame(frame, display: true)
        window.alphaValue = 1 - progress * 0.45
    }

    private func endDismissDrag(offset: CGFloat) {
        let startFrame = dismissDragStartFrame ?? targetFrame
        if offset >= dismissCompletionThreshold(for: startFrame) {
            dismissDragStartFrame = nil
            animateOut()
        } else {
            cancelDismissDrag()
        }
    }

    private func cancelDismissDrag() {
        guard let window = window else { return }
        let restoreFrame = dismissDragStartFrame ?? targetFrame
        let wasScrollDismissHostActive = isScrollDismissHostActive
        dismissDragStartFrame = nil
        isInteractiveDismissActive = false
        isScrollDismissHostActive = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if wasScrollDismissHostActive {
                thumbnailView?.animator().dismissContentOffsetX = 0
            } else {
                window.animator().setFrame(restoreFrame, display: true)
            }
            window.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                if wasScrollDismissHostActive, let window = self.window {
                    window.setFrame(self.targetFrame, display: true, animate: false)
                    self.thumbnailView?.resetDismissContentPosition()
                }
            }
        })
    }

    private func prepareScrollDismissHost() {
        guard let window = window, !isScrollDismissHostActive else { return }
        let startFrame = dismissDragStartFrame ?? window.frame
        let offscreenX = offscreenX(for: startFrame)
        let hostX = min(startFrame.minX, offscreenX)
        let hostMaxX = max(startFrame.maxX, offscreenX + startFrame.width)
        let hostFrame = NSRect(
            x: hostX,
            y: startFrame.minY,
            width: hostMaxX - hostX,
            height: startFrame.height
        )

        isScrollDismissHostActive = true
        window.setFrame(hostFrame, display: true, animate: false)
        thumbnailView?.dismissContentBaseX = startFrame.minX - hostFrame.minX
        thumbnailView?.dismissContentOffsetX = 0
    }

    private func animateScrollDismissHostOut() {
        guard let window = window else { return }
        let startFrame = dismissDragStartFrame ?? targetFrame
        let finalOffset = offscreenX(for: startFrame) - startFrame.minX

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            thumbnailView?.animator().dismissContentOffsetX = finalOffset
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                self.dismiss()
            }
        })
    }

    // MARK: - Drag as file

    private func startDrag(event: NSEvent) {
        guard let view = thumbnailView else { return }
        guard let encodedData = ImageEncoder.encode(image) else { return }

        let tempURL = TmpScratchDirectory.makeURL(filename: FilenameFormatter.defaultImageFilename())
        do { try encodedData.write(to: tempURL) } catch { return }

        let draggingItem = NSDraggingItem(pasteboardWriter: tempURL as NSURL)
        draggingItem.setDraggingFrame(view.bounds, contents: image)
        view.beginDraggingSession(with: [draggingItem], event: event, source: self)
        dismissTask?.cancel()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { dismiss() }
}

// MARK: - Thumbnail View

private class ThumbnailView: NSView {

    var onDragStarted: ((NSEvent) -> Void)?
    var onClose:    (() -> Void)?
    var onCopy:     (() -> Void)?
    var onSave:     (() -> Void)?
    var onPin:      (() -> Void)?
    var onEdit:     (() -> Void)?
    #if !OFFLINE
    var onUpload:   (() -> Void)?
    #endif
    var onDelete:   (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onSaveAll:  (() -> Void)?
    var onHoverEnter: (() -> Void)?
    var onHoverExit:  (() -> Void)?
    var onDismissDragStarted: ((ThumbnailDismissGesture) -> Void)?
    var onDismissDragChanged: ((CGFloat) -> Void)?
    var onDismissDragEnded: ((CGFloat) -> Void)?
    var onDismissDragCancelled: (() -> Void)?
    var onContextMenu: ((NSEvent, NSView) -> Void)?
    var dismissesTowardLeft: Bool = false
    @objc dynamic var dismissContentBaseX: CGFloat = 0 {
        didSet { needsDisplay = true }
    }
    @objc dynamic var dismissContentOffsetX: CGFloat = 0 {
        didSet { needsDisplay = true }
    }

    private var image: NSImage
    private var caption: String
    private var thumbSize: NSSize
    private(set) var isCompact = false
    private var dragStartScreenPoint: NSPoint?
    private var dragMode: DragMode = .idle
    private var dismissDragOffset: CGFloat = 0
    private var scrollDismissOffset: CGFloat = 0
    private var isScrollDismissing: Bool = false
    private var scrollGestureStartedOnButton: Bool = false
    private var scrollDismissEndTask: DispatchWorkItem?
    private var scrollDismissGlobalMonitor: Any?
    private var scrollDismissLocalMonitor: Any?
    private var isHovering: Bool = false
    private var trackingArea: NSTrackingArea?

    // Corner button hit rects (in view coords, updated in draw)
    private var closeBtnRect:  NSRect = .zero
    private var pinBtnRect:    NSRect = .zero
    private var editBtnRect:   NSRect = .zero
    #if !OFFLINE
    private var uploadBtnRect: NSRect = .zero
    #endif
    private var copyBtnRect:   NSRect = .zero
    private var saveBtnRect:   NSRect = .zero

    private var hoveredRect: NSRect = .zero

    private enum DragMode {
        case idle
        case button
        case pending
        case dismissing
        case exporting
    }

    private struct ScrollDismissSample {
        let rawDX: CGFloat
        let rawDY: CGFloat
        let didBegin: Bool
        let didEnd: Bool
        let hasGesturePhase: Bool
        let isTrackpadLike: Bool
    }

    deinit {
        removeScrollDismissMonitors()
    }

    func resetDismissContentPosition() {
        dismissContentBaseX = 0
        dismissContentOffsetX = 0
        frame = NSRect(origin: .zero, size: thumbSize)
        needsDisplay = true
    }

    #if CLIPY_CORE_TESTS
    func showHoverForSnapshot() { isHovering = true; needsDisplay = true }
    #endif

    func setCompact(_ compact: Bool, size: NSSize) {
        isCompact = compact
        thumbSize = size
        closeBtnRect = .zero; pinBtnRect = .zero; editBtnRect = .zero
        copyBtnRect = .zero; saveBtnRect = .zero
        #if !OFFLINE
        uploadBtnRect = .zero
        #endif
        frame.size = size
        needsDisplay = true
    }

    private var controlScale: CGFloat {
        guard thumbSize.width > 0, thumbSize.height > 0 else { return 1 }
        let baseScale = min(bounds.width / 268, bounds.height / 188)
        return min(max(baseScale, 0.55), 2.0)
    }

    private var thumbnailDrawRect: NSRect {
        NSRect(
            x: dismissContentBaseX + dismissContentOffsetX,
            y: 0,
            width: thumbSize.width,
            height: thumbSize.height
        )
    }

    private func scaled(_ value: CGFloat, minimum: CGFloat = 0) -> CGFloat {
        max(minimum, round(value * controlScale))
    }

    init(image: NSImage, thumbSize: NSSize, caption: String) {
        self.image = image
        self.thumbSize = thumbSize
        self.caption = caption
        super.init(frame: .zero)
        updateTrackingArea()
    }
    required init?(coder: NSCoder) { fatalError() }

    func updateImage(_ newImage: NSImage, caption: String) {
        image = newImage
        self.caption = caption
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    private func updateTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
        onHoverEnter?()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        hoveredRect = .zero
        needsDisplay = true
        onHoverExit?()
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        var rects = [closeBtnRect, pinBtnRect, editBtnRect, copyBtnRect, saveBtnRect]
        #if !OFFLINE
        rects.insert(uploadBtnRect, at: 3)
        #endif
        let hit = rects.first { $0.contains(p) } ?? .zero
        if hit != hoveredRect {
            hoveredRect = hit
            needsDisplay = true
        }
    }

    // MARK: - Drawing

    /// V3 card surface (mac.css --m-glass): light/dark translucent glass.
    private static let cardFill = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.94) : NSColor(white: 1, alpha: 0.92)
    }

    private var captionParts: (name: String, detail: String) {
        guard let range = caption.range(of: " · ") else { return (caption, "") }
        return (String(caption[..<range.lowerBound]), String(caption[range.upperBound...]))
    }

    private func drawCardBackground(_ card: NSRect, radius: CGFloat) {
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        Self.cardFill.setFill()
        path.fill()
        (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.1)).setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    private func drawAspectFill(in rect: NSRect, radius: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
        NSColor(white: 0.12, alpha: 1).setFill()
        rect.fill()
        let imgAspect = image.size.width / max(1, image.size.height)
        let viewAspect = rect.width / max(1, rect.height)
        let drawSize = imgAspect > viewAspect
            ? NSSize(width: rect.height * imgAspect, height: rect.height)
            : NSSize(width: rect.width, height: rect.width / max(0.0001, imgAspect))
        image.draw(in: NSRect(x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
                              width: drawSize.width, height: drawSize.height),
                   from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = thumbnailDrawRect
        let parts = captionParts
        if isCompact {
            // Earlier capture: 72×48 thumbnail + name / size (mac-capture-results.html `.th.small`).
            drawCardBackground(card, radius: 14)
            let thumbRect = NSRect(x: card.minX + 8, y: card.midY - 24, width: 72, height: 48)
            drawAspectFill(in: thumbRect, radius: 8)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let textX = thumbRect.maxX + 10
            let textW = max(0, card.maxX - textX - 10)
            (parts.name as NSString).draw(in: NSRect(x: textX, y: card.midY + 1, width: textW, height: 16),
                                          withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                           .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
            (parts.detail as NSString).draw(in: NSRect(x: textX, y: card.midY - 17, width: textW, height: 15),
                                            withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                                             .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: style])
            return
        }

        let cr: CGFloat = 14
        let footerH = scaled(32, minimum: 24)
        drawCardBackground(card, radius: cr)
        let inset: CGFloat = 6
        let r = NSRect(x: card.minX + inset, y: card.minY + footerH, width: card.width - inset * 2,
                       height: max(1, card.height - footerH - inset))
        drawAspectFill(in: r, radius: 10)

        // Footer: name · size … ⠿ drag out
        let fontSize = scaled(11.5, minimum: 9)
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let detailAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
        let dragTitle = L("Drag Out")
        let dragSize = (dragTitle as NSString).size(withAttributes: detailAttrs)
        let textY = card.minY + (footerH - dragSize.height) / 2 + 1
        var x = card.minX + 12
        let dragX = card.maxX - 10 - dragSize.width
        (dragTitle as NSString).draw(at: NSPoint(x: dragX, y: textY), withAttributes: detailAttrs)
        if let grip = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: fontSize, weight: .regular)) {
            let tinted = NSImage(size: grip.size, flipped: false) { rect in
                grip.draw(in: rect); NSColor.secondaryLabelColor.setFill(); rect.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: NSRect(x: dragX - 4 - grip.size.width, y: card.minY + (footerH - grip.size.height) / 2,
                                   width: grip.size.width, height: grip.size.height))
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let nameW = min((parts.name as NSString).size(withAttributes: nameAttrs).width, dragX - 30 - x)
        (parts.name as NSString).draw(in: NSRect(x: x, y: textY, width: max(0, nameW), height: dragSize.height + 2),
                                      withAttributes: nameAttrs.merging([.paragraphStyle: style]) { $1 })
        x += nameW + 4
        if !parts.detail.isEmpty, x < dragX - 30 {
            ("· " + parts.detail as NSString).draw(in: NSRect(x: x, y: textY, width: dragX - 30 - x, height: dragSize.height + 2),
                                                  withAttributes: detailAttrs.merging([.paragraphStyle: style]) { $1 })
        }

        guard isHovering else { return }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).addClip()
        NSColor(srgbRed: 8 / 255, green: 10 / 255, blue: 16 / 255, alpha: 0.42).setFill()
        r.fill()
        NSGraphicsContext.restoreGraphicsState()

        // Close: 22pt dark circle in the top-left corner.
        let cornerD = scaled(22, minimum: 16)
        let closeRect = NSRect(x: r.minX + 8, y: r.maxY - 8 - cornerD, width: cornerD, height: cornerD)
        closeBtnRect = closeRect
        NSColor(srgbRed: 20 / 255, green: 22 / 255, blue: 28 / 255, alpha: closeRect == hoveredRect ? 0.9 : 0.7).setFill()
        NSBezierPath(ovalIn: closeRect).fill()
        drawSymbol("xmark", in: closeRect, pointSize: scaled(9, minimum: 7))

        #if !OFFLINE
        let uploadRect = NSRect(x: r.maxX - 8 - cornerD, y: r.maxY - 8 - cornerD, width: cornerD, height: cornerD)
        uploadBtnRect = uploadRect
        NSColor(srgbRed: 20 / 255, green: 22 / 255, blue: 28 / 255, alpha: uploadRect == hoveredRect ? 0.9 : 0.7).setFill()
        NSBezierPath(ovalIn: uploadRect).fill()
        drawSymbol("icloud.and.arrow.up", in: uploadRect, pointSize: scaled(9, minimum: 7))
        #endif

        // 2×2 action grid: Copy (primary) / Save / Edit / Pin.
        let gap = scaled(6, minimum: 4)
        let side = scaled(10, minimum: 6)
        let grid = NSRect(x: r.minX + side, y: r.minY + side, width: r.width - side * 2,
                          height: max(20, r.height - side - scaled(38, minimum: 26)))
        let cellW = (grid.width - gap) / 2, cellH = (grid.height - gap) / 2
        let cells: [(NSRect, String, String, Bool)] = [
            (NSRect(x: grid.minX, y: grid.minY + cellH + gap, width: cellW, height: cellH), "doc.on.doc", L("Copy"), true),
            (NSRect(x: grid.minX + cellW + gap, y: grid.minY + cellH + gap, width: cellW, height: cellH), "square.and.arrow.down", L("Save"), false),
            (NSRect(x: grid.minX, y: grid.minY, width: cellW, height: cellH), "pencil", L("Edit"), false),
            (NSRect(x: grid.minX + cellW + gap, y: grid.minY, width: cellW, height: cellH), "pin", L("Pin"), false),
        ]
        copyBtnRect = cells[0].0; saveBtnRect = cells[1].0; editBtnRect = cells[2].0; pinBtnRect = cells[3].0
        let titleFont = NSFont.systemFont(ofSize: scaled(12, minimum: 9), weight: .semibold)
        for (rect, symbol, title, primary) in cells {
            let hit = rect == hoveredRect
            let bg = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
            (primary ? NSColor.controlAccentColor.withAlphaComponent(hit ? 0.9 : 1)
                     : NSColor.white.withAlphaComponent(hit ? 0.28 : 0.18)).setFill()
            bg.fill()
            NSColor.white.withAlphaComponent(0.3).setStroke()
            bg.lineWidth = 0.5
            if !primary { bg.stroke() }
            let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: NSColor.white]
            let textSize = (title as NSString).size(withAttributes: attrs)
            let iconW = scaled(12, minimum: 9)
            let total = iconW + 6 + textSize.width
            let startX = rect.midX - total / 2
            drawSymbol(symbol, in: NSRect(x: startX, y: rect.midY - iconW / 2, width: iconW, height: iconW), pointSize: scaled(10.5, minimum: 8))
            (title as NSString).draw(at: NSPoint(x: startX + iconW + 6, y: rect.midY - textSize.height / 2), withAttributes: attrs)
        }
    }

    private func drawSymbol(_ name: String, in rect: NSRect, pointSize: CGFloat) {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold)) else { return }
        let tinted = tintedWhite(symbol)
        tinted.draw(in: NSRect(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2,
                               width: symbol.size.width, height: symbol.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func tintedWhite(_ img: NSImage) -> NSImage {
        let result = NSImage(size: img.size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            img.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        return result
    }

    // MARK: - Mouse events

    override func mouseDown(with event: NSEvent) {
        dragStartScreenPoint = screenPoint(for: event)
        dismissDragOffset = 0
        let point = convert(event.locationInWindow, from: nil)
        dragMode = actionButtonRect(containing: point) == nil ? .pending : .button
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartScreenPoint else { return }
        let current = screenPoint(for: event)

        switch dragMode {
        case .button, .exporting:
            return
        case .dismissing:
            dismissDragOffset = max(0, (current.x - start.x) * dismissDirection)
            onDismissDragChanged?(dismissDragOffset)
            return
        case .idle, .pending:
            break
        }

        let dx = current.x - start.x
        let dy = current.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 4 else { return }

        let directionalOffset = dx * dismissDirection
        let isEdgewardDismiss = directionalOffset > 6 && abs(dx) >= max(6, abs(dy) * 0.35)
        if isEdgewardDismiss {
            dragMode = .dismissing
            dismissDragOffset = directionalOffset
            onDismissDragStarted?(.mouseDrag)
            onDismissDragChanged?(dismissDragOffset)
        } else if distance > 8 {
            dragMode = .exporting
            dragStartScreenPoint = nil
            onDragStarted?(event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if dragMode == .dismissing {
            onDismissDragEnded?(dismissDragOffset)
            resetMouseDragState()
            return
        }

        guard dragStartScreenPoint != nil else {
            resetMouseDragState()
            return
        }
        dragStartScreenPoint = nil
        let p = convert(event.locationInWindow, from: nil)
        defer { resetMouseDragState() }

        if closeBtnRect.contains(p)  { onClose?();  return }
        if pinBtnRect.contains(p)    { onPin?();    return }
        if editBtnRect.contains(p)   { onEdit?();   return }
        #if !OFFLINE
        if uploadBtnRect.contains(p) { onUpload?(); return }
        #endif
        if copyBtnRect.contains(p)   { onCopy?();   return }
        if saveBtnRect.contains(p)   { onSave?();   return }

        // Click anywhere else on thumbnail — dismiss
        if isHovering { onClose?() }
    }

    override func scrollWheel(with event: NSEvent) {
        handleScrollDismiss(sample: Self.scrollDismissSample(from: event), isOverButton: false)
    }

    private func handleScrollDismiss(sample: ScrollDismissSample, isOverButton: Bool?) {
        guard sample.isTrackpadLike else { return }

        if sample.didBegin {
            scrollDismissOffset = 0
            isScrollDismissing = false
            scrollGestureStartedOnButton = isOverButton ?? false
            scrollDismissEndTask?.cancel()
            scrollDismissEndTask = nil
        } else if !isScrollDismissing && scrollDismissOffset == 0 && scrollDismissEndTask == nil {
            scrollGestureStartedOnButton = isOverButton ?? scrollGestureStartedOnButton
        }

        guard !scrollGestureStartedOnButton else {
            if sample.didEnd {
                scrollGestureStartedOnButton = false
            }
            return
        }
        guard isScrollDismissing || abs(sample.rawDX) > max(0.5, abs(sample.rawDY) * 0.35) else { return }

        let directionalDelta = sample.rawDX * dismissDirection
        if directionalDelta > 0 {
            if !isScrollDismissing {
                isScrollDismissing = true
                installScrollDismissMonitors()
                onDismissDragStarted?(.scroll)
            }
            scrollDismissOffset += directionalDelta
            onDismissDragChanged?(scrollDismissOffset)
            scheduleScrollDismissEnd(after: scrollDismissFallbackDelay(for: sample))
        } else if scrollDismissOffset > 0 {
            scheduleScrollDismissEnd(after: scrollDismissFallbackDelay(for: sample))
        }

        if sample.didEnd {
            scrollGestureStartedOnButton = false
            scheduleScrollDismissEnd(after: 0.04)
        }
    }

    override func swipe(with event: NSEvent) {
        let directionalDelta = event.deltaX * dismissDirection
        guard directionalDelta > 0 else { return }
        scrollDismissEndTask?.cancel()
        scrollDismissEndTask = nil
        scrollDismissOffset = 0
        isScrollDismissing = true
        scrollGestureStartedOnButton = false
        removeScrollDismissMonitors()
        onDismissDragStarted?(.scroll)
        onDismissDragChanged?(120)
        onDismissDragEnded?(120)
        isScrollDismissing = false
    }

    private var dismissDirection: CGFloat {
        dismissesTowardLeft ? -1 : 1
    }

    private func resetMouseDragState() {
        dragStartScreenPoint = nil
        dragMode = .idle
        dismissDragOffset = 0
    }

    private func screenPoint(for event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private func actionButtonRect(containing point: NSPoint) -> NSRect? {
        var rects = [closeBtnRect, pinBtnRect, editBtnRect, copyBtnRect, saveBtnRect]
        #if !OFFLINE
        rects.insert(uploadBtnRect, at: 3)
        #endif
        return rects.first { !$0.isEmpty && $0.contains(point) }
    }

    private static func scrollDismissSample(from event: NSEvent) -> ScrollDismissSample {
        let didEnd = event.phase.contains(.ended)
            || event.phase.contains(.cancelled)
            || event.momentumPhase.contains(.ended)
            || event.momentumPhase.contains(.cancelled)
        let hasGesturePhase = event.phase != [] || event.momentumPhase != []
        return ScrollDismissSample(
            rawDX: event.scrollingDeltaX,
            rawDY: event.scrollingDeltaY,
            didBegin: event.phase.contains(.began),
            didEnd: didEnd,
            hasGesturePhase: hasGesturePhase,
            isTrackpadLike: hasGesturePhase || event.hasPreciseScrollingDeltas
        )
    }

    private func installScrollDismissMonitors() {
        guard scrollDismissGlobalMonitor == nil && scrollDismissLocalMonitor == nil else { return }

        scrollDismissGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let sample = Self.scrollDismissSample(from: event)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isScrollDismissing else { return }
                self.handleScrollDismiss(sample: sample, isOverButton: nil)
            }
        }

        scrollDismissLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self = self, self.isScrollDismissing else { return event }
            if let eventWindow = event.window, eventWindow === self.window { return event }
            self.handleScrollDismiss(sample: Self.scrollDismissSample(from: event), isOverButton: nil)
            return event
        }
    }

    private func removeScrollDismissMonitors() {
        if let monitor = scrollDismissGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            scrollDismissGlobalMonitor = nil
        }
        if let monitor = scrollDismissLocalMonitor {
            NSEvent.removeMonitor(monitor)
            scrollDismissLocalMonitor = nil
        }
    }

    private func scheduleScrollDismissEnd(after delay: TimeInterval = 0.12) {
        scrollDismissEndTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.finishScrollDismiss()
        }
        scrollDismissEndTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func scrollDismissFallbackDelay(for sample: ScrollDismissSample) -> TimeInterval {
        sample.hasGesturePhase ? 0.8 : 0.45
    }

    private func finishScrollDismiss() {
        scrollDismissEndTask?.cancel()
        scrollDismissEndTask = nil
        removeScrollDismissMonitors()
        guard scrollDismissOffset > 0 else {
            isScrollDismissing = false
            scrollGestureStartedOnButton = false
            return
        }
        let offset = scrollDismissOffset
        scrollDismissOffset = 0
        isScrollDismissing = false
        scrollGestureStartedOnButton = false
        onDismissDragEnded?(offset)
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(event, self)
    }
}
