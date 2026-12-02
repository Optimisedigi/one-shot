import AppKit

final class EditorCanvasView: NSView {
    private static let resizeDragSensitivity: CGFloat = 0.22
    /// Boxes/pixelate stretch; a bit quicker than uniform scale so edges don't feel sluggish.
    private static let stretchDragSensitivity: CGFloat = 0.38

    weak var windowController: EditorWindowController?

    var tool: EditorTool = .rectangle {
        didSet { needsDisplay = true }
    }

    private var baseImage: NSImage
    private var annotations: [Annotation] = []
    private var undoStack: [[Annotation]] = []
    /// In-app duplicate of the last copied annotation. Independent of the
    /// system pasteboard so Cmd-C of a shape never replaces the screenshot copy.
    private var copiedAnnotation: Annotation?
    /// How many times the current clipboard has been pasted, so each copy steps aside.
    private var pasteCount = 0
    private enum DragMode {
        case drawing(start: NSPoint, current: NSPoint)
        case moving(index: Int, offset: NSPoint)
        case resizing(index: Int, handle: ResizeHandle, originalBounds: NSRect, grabPoint: NSPoint)
    }

    private enum ResizeHandle: CaseIterable {
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight
        case left
        case right
        case top
        case bottom

        var isCorner: Bool {
            switch self {
            case .bottomLeft, .bottomRight, .topLeft, .topRight: return true
            case .left, .right, .top, .bottom: return false
            }
        }
    }

    private struct PixelateCacheKey: Hashable {
        let minX: CGFloat
        let minY: CGFloat
        let width: CGFloat
        let height: CGFloat
        let scale: CGFloat
    }

    private var dragMode: DragMode?
    /// Points the cursor travelled while drawing, so the Curve tool can turn
    /// the shape of the drag into the arc of the arrow.
    private var dragPath: [NSPoint] = []
    /// Whether Shift is held during the current drag, pinning new arrows to the
    /// horizontal or vertical axis they are pulled along.
    private var dragShiftHeld = false
    private var pixelateCache: [PixelateCacheKey: NSImage] = [:]
    private var activeTextView: MultilineCommittingTextView?
    private var activeTextOrigin: NSPoint?
    /// Index of a committed annotation being re-edited in the inline editor;
    /// nil while typing a brand-new one.
    private var activeTextEditIndex: Int?
    private var activeTextToolbar: InlineTextToolbar?
    // Last text styling the user picked, reused by the next text annotation
    // and by later screenshots in this session.
    private static var textFontSize: CGFloat = Annotation.defaultTextFontSize
    private static var textColor: NSColor = TextAnnotationStyle.defaultColor
    private static var textBackground: NSColor = TextAnnotationStyle.defaultBackgroundColor
    private var selectedAnnotationIndex: Int? {
        didSet {
            explicitSelection = false
            onSelectionChange?(selectedAnnotationColor, selectedAnnotationBorderColor, selectedAnnotationWeight)
            updateSelectionToolbar()
        }
    }
    /// True only after the user clicks a shape to grab it. Shapes that are
    /// auto-selected just because they were drawn, typed or pasted must not be
    /// copy/paste targets, so Cmd-C right after creating one copies the
    /// screenshot instead of duplicating the shape.
    private var explicitSelection = false

    private func selectExplicitly(_ index: Int) {
        selectedAnnotationIndex = index
        explicitSelection = true
    }
    /// Font/color toolbar shown above an already-committed text annotation
    /// whenever it's (re)selected, so it isn't only visible while first typing.
    private var selectionTextToolbar: InlineTextToolbar?
    private var zoom: CGFloat = 1
    private var activeNumberField: NSTextField?
    private var activeNumberFieldIndex: Int?

    var onSelectionChange: ((NSColor?, NSColor?, CGFloat?) -> Void)?

    var selectedAnnotationColor: NSColor? {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return nil }
        return annotations[selectedAnnotationIndex].color
    }

    var selectedAnnotationBorderColor: NSColor? {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return nil }
        let annotation = annotations[selectedAnnotationIndex]
        return annotation.hasBorderColor ? annotation.borderColor : nil
    }

    var selectedAnnotationWeight: CGFloat? {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return nil }
        return weight(for: annotations[selectedAnnotationIndex])
    }

    var isEditingText: Bool {
        activeTextView != nil || activeNumberField != nil
    }

    // Cmd-C goes to the inline editor only when text in it is highlighted.
    var wantsTextCopy: Bool {
        if activeNumberField != nil { return true }
        guard let textView = activeTextView else { return false }
        return textView.selectedRange().length > 0
    }

    init(image: NSImage) {
        self.baseImage = image
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        window?.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
        bounds.fill()

        let rect = imageRect
        NSColor.black.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: -3, dy: -3).offsetBy(dx: 0, dy: -2), xRadius: 5, yRadius: 5).fill()
        baseImage.draw(in: rect, from: NSRect(origin: .zero, size: baseImage.size), operation: .sourceOver, fraction: 1)
        NSColor.separatorColor.setStroke()
        let imageOutline = NSBezierPath(rect: rect)
        imageOutline.lineWidth = 2
        imageOutline.stroke()

        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: rect.minX, yBy: rect.minY)
        transform.scaleX(by: rect.width / baseImage.size.width, yBy: rect.height / baseImage.size.height)
        transform.concat()
        drawAnnotations(annotations)
        drawPreview()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragShiftHeld = event.modifierFlags.contains(.shift)
        commitActiveText()
        commitActiveNumberEdit(apply: true)
        let clickCount = event.clickCount
        guard let point = imagePoint(from: event.locationInWindow) else { return }
        if let handleHit = resizeHandleHit(at: point) {
            recordUndoState()
            selectExplicitly(handleHit.index)
            dragMode = .resizing(
                index: handleHit.index,
                handle: handleHit.handle,
                originalBounds: annotationBounds(annotations[handleHit.index]),
                grabPoint: point
            )
            needsDisplay = true
            return
        }
        if let annotationIndex = annotationIndex(at: point) {
            let annotation = annotations[annotationIndex]
            // Double-clicking inside a Step badge opens it for number editing.
            // Single-click selects and allows drag/resize like any annotation.
            if annotation.isStep, clickCount >= 2, stepNumberHitTest(annotation, at: point) {
                beginNumberEdit(at: annotationIndex)
                return
            }
            // Double-clicking committed text reopens it in the inline editor
            // so its wording can be changed, not just moved or deleted.
            if case .text = annotation.kind, clickCount >= 2 {
                beginTextEdit(at: annotationIndex)
                return
            }
            // The active tool wins over selection when it draws a different
            // kind than the one under the cursor: clicking inside an existing
            // box with Step/Pixelate/Text must add a new annotation, not grab
            // the box. Same-kind clicks still select, so boxes stay draggable
            // with the Rectangle tool.
            if !tool.creates(annotation) {
                selectedAnnotationIndex = nil
                if tool == .text {
                    beginInlineText(at: point)
                } else {
                    dragMode = .drawing(start: point, current: point)
                    needsDisplay = true
                }
                return
            }
            selectExplicitly(annotationIndex)
            recordUndoState()
            dragMode = .moving(index: annotationIndex, offset: moveOffset(for: annotation, at: point))
            needsDisplay = true
            return
        }
        selectedAnnotationIndex = nil
        if tool == .text {
            beginInlineText(at: point)
            return
        }
        if tool == .step {
            dragMode = .drawing(start: point, current: point)
            needsDisplay = true
            return
        }
        dragMode = .drawing(start: point, current: point)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = imagePoint(from: event.locationInWindow, clamped: true)
        switch dragMode {
        case .drawing(let start, _):
            dragShiftHeld = event.modifierFlags.contains(.shift)
            dragMode = .drawing(start: start, current: drawingEnd(from: start, to: point))
            if dragPath.isEmpty { dragPath.append(start) }
            dragPath.append(point)
        case .moving(let index, let offset):
            moveAnnotation(at: index, to: point, offset: offset)
            positionSelectionToolbar()
        case .resizing(let index, let handle, let originalBounds, let grabPoint):
            resizeAnnotation(at: index, handle: handle, originalBounds: originalBounds, from: grabPoint, to: point)
            onSelectionChange?(selectedAnnotationColor, selectedAnnotationBorderColor, selectedAnnotationWeight)
            positionSelectionToolbar()
        case nil:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let dragMode else { return }
        defer {
            self.dragMode = nil
            dragPath = []
            needsDisplay = true
        }

        switch dragMode {
        case .drawing(let start, _):
            dragShiftHeld = event.modifierFlags.contains(.shift)
            let end = drawingEnd(from: start, to: imagePoint(from: event.locationInWindow, clamped: true))
            let rect = Geometry.normalizedRect(from: start, to: end)
            switch tool {
            case .rectangle where rect.width > 2 && rect.height > 2:
                recordUndoState()
                annotations.append(Annotation(kind: .rectangle(rect), lineWidth: Annotation.defaultRectangleLineWidth))
                selectedAnnotationIndex = annotations.indices.last
            case .arrow where distance(start, end) > 2:
                recordUndoState()
                annotations.append(Annotation(kind: .arrow(start: start, end: end, bend: 0), lineWidth: Annotation.defaultArrowLineWidth))
                selectedAnnotationIndex = annotations.indices.last
            case .curve where distance(start, end) > 2:
                recordUndoState()
                annotations.append(Annotation(kind: .arrow(start: start, end: end, bend: dragShiftHeld ? 0 : currentDragBend()), lineWidth: Annotation.defaultArrowLineWidth))
                selectedAnnotationIndex = annotations.indices.last
            case .pixelate where rect.width > 2 && rect.height > 2:
                recordUndoState()
                annotations.append(Annotation(kind: .pixelate(rect), lineWidth: Annotation.defaultPixelBlockScale))
                selectedAnnotationIndex = annotations.indices.last
            case .step:
                let dragDistance = distance(start, end)
                let radius: CGFloat
                if dragDistance > 2 {
                    radius = clamp(dragDistance, min: Annotation.minimumStepRadius, max: Annotation.maximumStepRadius)
                } else {
                    radius = Annotation.defaultStepRadius
                }
                recordUndoState()
                annotations.append(Annotation(kind: .step(number: nextStepNumber(), center: start, radius: radius)))
                selectedAnnotationIndex = annotations.indices.last
            default:
                return
            }
        case .moving(let index, _), .resizing(let index, _, _, _):
            selectExplicitly(index)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        // Pressing or releasing Shift mid-drag re-snaps the arrow preview
        // immediately instead of waiting for the mouse to move again.
        if case .drawing(let start, _) = dragMode {
            dragShiftHeld = event.modifierFlags.contains(.shift)
            dragMode = .drawing(start: start, current: drawingEnd(from: start, to: imagePoint(from: event.locationInWindow, clamped: true)))
            needsDisplay = true
        }
        super.flagsChanged(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "s" {
            commitActiveText()
            saveToDesktop(closeAfterSave: true)
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c", activeTextView == nil {
            copySelectionOrImage()
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v", activeTextView == nil {
            pasteCopiedAnnotation()
        } else if isUndoShortcut(event) {
            undoLastChange()
        } else if event.keyCode == 53 {
            cancelEditingOrClose()
        } else if event.keyCode == 51 {
            deleteSelectedAnnotation()
        } else if event.charactersIgnoringModifiers == "+" || event.charactersIgnoringModifiers == "=" {
            zoom = min(zoom * 1.2, 6)
            needsDisplay = true
        } else if event.charactersIgnoringModifiers == "-" {
            zoom = max(zoom / 1.2, 0.2)
            needsDisplay = true
        } else if event.charactersIgnoringModifiers == "0" {
            zoom = 1
            needsDisplay = true
        } else {
            super.keyDown(with: event)
        }
    }

    func cancelEditingOrClose() {
        if activeTextView != nil {
            commitActiveText()
        } else {
            window?.close()
        }
    }

    func undoLastChange() {
        commitActiveText()
        guard let previousAnnotations = undoStack.popLast() else { return }
        pixelateCache.removeAll()
        annotations = previousAnnotations
        selectedAnnotationIndex = annotations.indices.last
        needsDisplay = true
    }

    private func deleteSelectedAnnotation() {
        guard let index = selectedAnnotationIndex, annotations.indices.contains(index) else { return }
        recordUndoState()
        annotations.remove(at: index)
        pixelateCache.removeAll()
        if annotations.isEmpty {
            selectedAnnotationIndex = nil
        } else {
            selectedAnnotationIndex = min(index, annotations.count - 1)
        }
        needsDisplay = true
    }

    private func recordUndoState() {
        pixelateCache.removeAll()
        undoStack.append(annotations)
    }

    /// Cmd-C: duplicate the clicked shape, or copy the screenshot when no
    /// shape was explicitly selected (just having drawn one doesn't count).
    func copySelectionOrImage() {
        if copySelectedAnnotation() { return }
        copyToClipboard()
    }

    @discardableResult
    func copySelectedAnnotation() -> Bool {
        guard explicitSelection,
              let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return false }
        copiedAnnotation = annotations[selectedAnnotationIndex]
        pasteCount = 0
        return true
    }

    func pasteCopiedAnnotation() {
        commitActiveText()
        commitActiveNumberEdit(apply: true)
        guard var copy = copiedAnnotation else { return }
        recordUndoState()
        pasteCount += 1
        let step = CGFloat(pasteCount) * 24
        copy.kind = offsetKind(copy.kind, by: NSPoint(x: step, y: -step))
        annotations.append(copy)
        selectedAnnotationIndex = annotations.indices.last
        needsDisplay = true
    }

    /// Saves like Cmd-S, then puts the saved *file* on the pasteboard rather
    /// than raw image data, so pasting into a terminal yields its path.
    func copyToClipboard() {
        commitActiveText()
        guard let url = saveToDesktop() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        window?.close()
    }

    func saveAs() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [ScreenshotEncoder.contentType]
        panel.nameFieldStringValue = "SC.\(ScreenshotEncoder.fileExtension)"
        panel.directoryURL = Self.desktopDirectoryURL
        commitActiveText()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let data = self?.encodedFinalImage() else { return }
            do {
                try data.write(to: url)
                self?.window?.close()
            } catch {
                NSAlert.show(message: "Save failed", informativeText: error.localizedDescription)
            }
        }
    }

    private var imageRect: NSRect {
        var rect = Geometry.aspectFitRect(imageSize: baseImage.size, in: bounds.insetBy(dx: 8, dy: 8))
        let center = NSPoint(x: rect.midX, y: rect.midY)
        rect.size.width *= zoom
        rect.size.height *= zoom
        rect.origin.x = center.x - rect.width / 2
        rect.origin.y = center.y - rect.height / 2
        return rect
    }

    private func imagePoint(from windowPoint: NSPoint) -> NSPoint? {
        let point = convert(windowPoint, from: nil)
        let rect = imageRect
        guard rect.contains(point) else { return nil }
        return imagePoint(fromViewPoint: point, in: rect)
    }

    private func imagePoint(from windowPoint: NSPoint, clamped: Bool) -> NSPoint {
        let point = convert(windowPoint, from: nil)
        let rect = imageRect
        guard clamped else { return imagePoint(fromViewPoint: point, in: rect) }
        let clampedPoint = NSPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
        return imagePoint(fromViewPoint: clampedPoint, in: rect)
    }

    private func imagePoint(fromViewPoint point: NSPoint, in rect: NSRect) -> NSPoint {
        NSPoint(
            x: ((point.x - rect.minX) / rect.width) * baseImage.size.width,
            y: ((point.y - rect.minY) / rect.height) * baseImage.size.height
        )
    }

    /// How far the in-progress drag bowed away from a straight line.
    private func currentDragBend() -> CGFloat {
        ArrowShape.bend(fromDragPath: dragPath)
    }

    /// End point of an in-progress drag. While Shift is held, new arrows snap to
    /// the horizontal or vertical axis they are being pulled along.
    private func drawingEnd(from start: NSPoint, to end: NSPoint) -> NSPoint {
        guard dragShiftHeld, tool == .arrow || tool == .curve else { return end }
        return Geometry.axisLockedPoint(from: start, to: end)
    }

    private func drawPreview() {
        guard case .drawing(let start, let current) = dragMode else { return }
        switch tool {
        case .rectangle:
            drawRectangle(Geometry.normalizedRect(from: start, to: current), color: .systemRed, lineWidth: Annotation.defaultRectangleLineWidth)
        case .arrow:
            drawArrow(start: start, end: current, bend: 0, color: .systemRed, lineWidth: Annotation.defaultArrowLineWidth)
        case .curve:
            drawArrow(start: start, end: current, bend: dragShiftHeld ? 0 : currentDragBend(), color: .systemRed, lineWidth: Annotation.defaultArrowLineWidth)
        case .text:
            break
        case .pixelate:
            let rect = Geometry.normalizedRect(from: start, to: current)
            NSColor.systemRed.withAlphaComponent(0.18).setFill()
            rect.fill()
            drawRectangle(rect, color: .systemRed, lineWidth: Annotation.defaultRectangleLineWidth)
        case .step:
            let dragDistance = distance(start, current)
            if dragDistance > 2 {
                let radius = clamp(dragDistance, min: Annotation.minimumStepRadius, max: Annotation.maximumStepRadius)
                drawStep(number: nextStepNumber(), center: start, radius: radius, color: .systemRed, borderColor: .white)
            } else {
                drawStep(number: nextStepNumber(), center: start, radius: Annotation.defaultStepRadius, color: .systemRed.withAlphaComponent(0.5), borderColor: .white)
            }
        }
    }

    private func drawAnnotations(_ annotations: [Annotation]) {
        for (index, annotation) in annotations.enumerated() {
            // The annotation being re-edited is drawn by the inline editor
            // instead; drawing both would stack two cards.
            if index == activeTextEditIndex { continue }
            switch annotation.kind {
            case .rectangle(let rect):
                drawRectangle(rect, color: annotation.color, lineWidth: annotation.lineWidth)
            case .arrow(let start, let end, let bend):
                drawArrow(start: start, end: end, bend: bend, color: annotation.color, lineWidth: annotation.lineWidth)
            case .text(let text, let origin, let fontSize):
                drawText(text, at: origin, color: annotation.color, backgroundColor: annotation.borderColor, fontSize: fontSize)
            case .pixelate(let rect):
                drawCachedPixelate(rect, scale: annotation.lineWidth)
            case .step(let number, let center, let radius):
                drawStep(number: number, center: center, radius: radius, color: annotation.color, borderColor: annotation.borderColor)
            }
            if index == selectedAnnotationIndex {
                drawSelectionHighlight(for: annotation)
            }
        }
    }

    private func nextStepNumber() -> Int {
        annotations.filter { annotation in
            if case .step = annotation.kind { return true }
            return false
        }.count + 1
    }

    /// True when `point` lands inside the filled number area of a Step
    /// badge. Used to decide whether a double-click opens the number editor
    /// (vs. selecting/moving the badge as a whole).
    private func stepNumberHitTest(_ annotation: Annotation, at point: NSPoint) -> Bool {
        guard case .step(_, let center, let radius) = annotation.kind else { return false }
        let ringWidth = Annotation.stepRingWidth(for: radius)
        let numberRadius = max(radius * 0.4, radius - ringWidth)
        return distance(point, center) <= numberRadius
    }

    private func beginNumberEdit(at index: Int) {
        commitActiveText()
        commitActiveNumberEdit(apply: true)
        guard annotations.indices.contains(index), case .step(let number, let center, let radius) = annotations[index].kind else { return }
        selectedAnnotationIndex = nil
        let viewCenter = viewPoint(fromImagePoint: center)
        let viewRadius = radius * (imageRect.width / max(baseImage.size.width, 1))
        let size = max(26, viewRadius * 1.3)
        let field = NSTextField(frame: NSRect(x: viewCenter.x - size / 2, y: viewCenter.y - size / 2, width: size, height: size))
        field.stringValue = String(number)
        field.alignment = .center
        field.font = .systemFont(ofSize: 14, weight: .bold)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = true
        field.backgroundColor = .white
        field.textColor = .black
        field.wantsLayer = true
        field.layer?.cornerRadius = size / 2
        field.layer?.masksToBounds = true
        field.delegate = self
        addSubview(field)
        activeNumberField = field
        activeNumberFieldIndex = index
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func commitActiveNumberEdit(apply: Bool) {
        guard let field = activeNumberField, let index = activeNumberFieldIndex else { return }
        activeNumberField = nil
        activeNumberFieldIndex = nil
        defer {
            field.removeFromSuperview()
            if window?.firstResponder === field.currentEditor() { window?.makeFirstResponder(self) }
            needsDisplay = true
        }
        guard apply, annotations.indices.contains(index), case .step(_, let center, let radius) = annotations[index].kind else { return }
        if let newNumber = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), newNumber > 0 {
            recordUndoState()
            annotations[index].kind = .step(number: newNumber, center: center, radius: radius)
            selectedAnnotationIndex = index
        }
    }

    private func drawCachedPixelate(_ rect: NSRect, scale: CGFloat) {
        let key = PixelateCacheKey(minX: rect.minX, minY: rect.minY, width: rect.width, height: rect.height, scale: scale)
        if let image = pixelateCache[key] {
            image.draw(in: rect, from: NSRect(origin: .zero, size: image.size), operation: .copy, fraction: 1)
            return
        }
        if let image = PixelateRenderer.pixelatedImage(from: baseImage, rect: rect, scale: scale) {
            pixelateCache[key] = image
            image.draw(in: rect, from: NSRect(origin: .zero, size: image.size), operation: .copy, fraction: 1)
        } else {
            NSColor.black.withAlphaComponent(0.85).setFill()
            rect.fill()
        }
    }

    private func beginInlineText(at imagePoint: NSPoint) {
        beginInlineText(at: imagePoint, editing: nil, initialText: "")
    }

    /// Reopens a committed text annotation in the inline editor, pre-filled
    /// with its wording and its own style (not whatever was typed last).
    private func beginTextEdit(at index: Int) {
        guard annotations.indices.contains(index),
              case .text(let text, let origin, let fontSize) = annotations[index].kind else { return }
        let annotation = annotations[index]
        Self.textFontSize = fontSize
        Self.textColor = annotation.color
        Self.textBackground = annotation.borderColor
        selectedAnnotationIndex = nil
        beginInlineText(at: origin, editing: index, initialText: text)
    }

    private func beginInlineText(at imagePoint: NSPoint, editing editIndex: Int?, initialText: String) {
        commitActiveText()
        // Size and colors stay where the last text left them.
        let fieldOrigin = viewPoint(fromImagePoint: imagePoint)
        let textView = MultilineCommittingTextView(frame: NSRect(x: fieldOrigin.x, y: fieldOrigin.y, width: 120, height: 40))
        textView.onEscape = { [weak self] in self?.commitActiveText() }
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Default 5pt padding would offset the text from the card inset we
        // measure with, clipping the right edge.
        textView.textContainer?.lineFragmentPadding = 0
        textView.drawsBackground = false
        textView.wantsLayer = true
        textView.layer?.masksToBounds = false
        textView.delegate = self
        addSubview(textView)
        if !initialText.isEmpty {
            textView.string = initialText
        }
        activeTextView = textView
        activeTextOrigin = imagePoint
        activeTextEditIndex = editIndex

        let toolbar = InlineTextToolbar(fontSize: Self.textFontSize, color: Self.textColor, backgroundColor: Self.textBackground)
        toolbar.onFontSize = { [weak self] size in
            Self.textFontSize = size
            self?.applyInlineTextStyle(repositionToolbar: false)
        }
        toolbar.onColor = { [weak self] color in
            Self.textColor = color
            self?.applyInlineTextStyle()
        }
        toolbar.onBackgroundColor = { [weak self] color in
            Self.textBackground = color
            self?.applyInlineTextStyle()
        }
        addSubview(toolbar)
        activeTextToolbar = toolbar

        applyInlineTextStyle()
        window?.makeFirstResponder(textView)
    }

    /// Keeps the inline editor looking exactly like the committed annotation:
    /// padded rounded card, in the current font size, text and card color.
    /// Font-size changes leave the toolbar where it is; only typing and color
    /// changes re-place it next to the box.
    private func applyInlineTextStyle(repositionToolbar: Bool = true) {
        guard let textView = activeTextView else { return }
        let viewFontSize = Self.textFontSize * (imageRect.width / max(baseImage.size.width, 1))
        let pad = TextAnnotationStyle.padding(for: viewFontSize)
        textView.font = TextAnnotationStyle.font(ofSize: viewFontSize)
        textView.backgroundColor = .clear
        textView.textColor = Self.textColor
        textView.insertionPointColor = Self.textColor
        textView.typingAttributes = TextAnnotationStyle.attributes(color: Self.textColor, fontSize: viewFontSize)
        // Style changes and the re-edit prefill must restyle text already in
        // the buffer, not just what gets typed next, so the editor always
        // matches what drawText will paint on commit.
        if let storage = textView.textStorage, storage.length > 0 {
            storage.setAttributes(
                TextAnnotationStyle.attributes(color: Self.textColor, fontSize: viewFontSize),
                range: NSRange(location: 0, length: storage.length)
            )
        }
        textView.textContainerInset = pad
        textView.layer?.backgroundColor = Self.textBackground.cgColor
        textView.layer?.cornerRadius = TextAnnotationStyle.cornerRadius(for: viewFontSize)
        let shadow = TextAnnotationStyle.cardShadow(for: viewFontSize)
        textView.layer?.shadowColor = shadow.shadowColor?.cgColor
        textView.layer?.shadowOpacity = 1
        textView.layer?.shadowRadius = shadow.shadowBlurRadius
        textView.layer?.shadowOffset = NSSize(width: shadow.shadowOffset.width, height: -shadow.shadowOffset.height)
        textView.minSize = NSSize(width: pad.width * 2, height: pad.height * 2)
        sizeInlineTextToFit(repositionToolbar: repositionToolbar)
    }

    private func sizeInlineTextToFit(repositionToolbar: Bool = true) {
        guard let textView = activeTextView, let origin = activeTextOrigin else { return }
        let viewFontSize = Self.textFontSize * (imageRect.width / max(baseImage.size.width, 1))
        let pad = TextAnnotationStyle.padding(for: viewFontSize)
        let size = TextAnnotationStyle.textSize(textView.string.isEmpty ? " " : textView.string, fontSize: viewFontSize)
        let fieldOrigin = viewPoint(fromImagePoint: origin)
        textView.frame = NSRect(
            x: fieldOrigin.x - pad.width,
            y: fieldOrigin.y - pad.height,
            width: size.width + pad.width * 2,
            height: size.height + pad.height * 2
        )
        if repositionToolbar {
            positionTextToolbar()
        }
    }

    private func positionTextToolbar() {
        guard let toolbar = activeTextToolbar, let textView = activeTextView else { return }
        let size = toolbar.fittingSize
        let x = min(max(4, textView.frame.minX), max(4, bounds.width - size.width - 4))
        var y = textView.frame.maxY + 8
        if y + size.height > bounds.maxY {
            y = max(4, textView.frame.minY - size.height - 8)
        }
        toolbar.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Shows (or hides) the font/color toolbar for the current selection.
    /// Only one of this and `activeTextToolbar` (the create/edit-time one) is
    /// ever on screen at once.
    private func updateSelectionToolbar() {
        selectionTextToolbar?.removeFromSuperview()
        selectionTextToolbar = nil
        guard activeTextView == nil,
              let index = selectedAnnotationIndex, annotations.indices.contains(index),
              case .text = annotations[index].kind else { return }

        let annotation = annotations[index]
        let toolbar = InlineTextToolbar(fontSize: weight(for: annotation), color: annotation.color, backgroundColor: annotation.borderColor)
        toolbar.onFontSize = { [weak self] size in
            Self.textFontSize = size
            self?.applyWeightToSelectedAnnotation(size)
        }
        toolbar.onColor = { [weak self] color in
            Self.textColor = color
            self?.applyColorToSelectedAnnotation(color)
        }
        toolbar.onBackgroundColor = { [weak self] color in
            Self.textBackground = color
            self?.applyBorderColorToSelectedAnnotation(color)
        }
        addSubview(toolbar)
        selectionTextToolbar = toolbar
        positionSelectionToolbar()
    }

    /// Keeps the selection toolbar glued above the text box as it's moved or resized.
    private func positionSelectionToolbar() {
        guard let toolbar = selectionTextToolbar,
              let index = selectedAnnotationIndex, annotations.indices.contains(index) else { return }
        let imageBounds = annotationBounds(annotations[index])
        let origin = viewPoint(fromImagePoint: imageBounds.origin)
        let farCorner = viewPoint(fromImagePoint: NSPoint(x: imageBounds.maxX, y: imageBounds.maxY))
        let bounds = NSRect(x: min(origin.x, farCorner.x), y: min(origin.y, farCorner.y), width: abs(farCorner.x - origin.x), height: abs(farCorner.y - origin.y))
        let size = toolbar.fittingSize
        let x = min(max(4, bounds.minX), max(4, self.bounds.width - size.width - 4))
        var y = bounds.maxY + 8
        if y + size.height > self.bounds.maxY {
            y = max(4, bounds.minY - size.height - 8)
        }
        toolbar.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func commitActiveText() {
        guard let textView = activeTextView else { return }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = activeTextOrigin
        let editIndex = activeTextEditIndex
        textView.removeFromSuperview()
        activeTextToolbar?.removeFromSuperview()
        activeTextToolbar = nil
        activeTextView = nil
        activeTextOrigin = nil
        activeTextEditIndex = nil
        window?.makeFirstResponder(self)
        defer { needsDisplay = true }

        if text.isEmpty {
            // Clearing the wording while re-editing removes the annotation,
            // just as committing empty new text creates nothing.
            if let editIndex, isTextAnnotation(at: editIndex) {
                recordUndoState()
                annotations.remove(at: editIndex)
                pixelateCache.removeAll()
                selectedAnnotationIndex = nil
            }
            return
        }
        guard let origin else { return }
        recordUndoState()
        let committed = Annotation(kind: .text(text, origin: origin, fontSize: Self.textFontSize), color: Self.textColor, borderColor: Self.textBackground)
        if let editIndex, isTextAnnotation(at: editIndex) {
            // Rewrite in place so the annotation keeps its spot in the stack.
            annotations[editIndex] = committed
            selectedAnnotationIndex = editIndex
        } else {
            annotations.append(committed)
            selectedAnnotationIndex = annotations.indices.last
        }
    }

    private func isTextAnnotation(at index: Int) -> Bool {
        guard annotations.indices.contains(index), case .text = annotations[index].kind else { return false }
        return true
    }

    func applyColorToSelectedAnnotation(_ color: NSColor) {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return }
        recordUndoState()
        annotations[selectedAnnotationIndex].color = color
        onSelectionChange?(color, selectedAnnotationBorderColor, selectedAnnotationWeight)
        needsDisplay = true
    }

    func applyBorderColorToSelectedAnnotation(_ color: NSColor) {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex),
              annotations[selectedAnnotationIndex].hasBorderColor else { return }
        recordUndoState()
        annotations[selectedAnnotationIndex].borderColor = color
        onSelectionChange?(selectedAnnotationColor, color, selectedAnnotationWeight)
        needsDisplay = true
    }

    func applyWeightToSelectedAnnotation(_ weight: CGFloat) {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return }
        recordUndoState()
        switch annotations[selectedAnnotationIndex].kind {
        case .rectangle, .arrow:
            annotations[selectedAnnotationIndex].lineWidth = clamp(weight, min: Annotation.minimumLineWidth, max: Annotation.maximumLineWidth)
        case .pixelate:
            annotations[selectedAnnotationIndex].lineWidth = clamp(weight, min: Annotation.minimumPixelBlockScale, max: Annotation.maximumPixelBlockScale)
        case .text(let text, let origin, _):
            annotations[selectedAnnotationIndex].kind = .text(text, origin: origin, fontSize: clamp(weight, min: Annotation.minimumTextFontSize, max: Annotation.maximumTextFontSize))
        case .step(let number, let center, _):
            annotations[selectedAnnotationIndex].kind = .step(number: number, center: center, radius: clamp(weight, min: Annotation.minimumStepRadius, max: Annotation.maximumStepRadius))
        }
        onSelectionChange?(selectedAnnotationColor, selectedAnnotationBorderColor, selectedAnnotationWeight)
        needsDisplay = true
    }

    private func weight(for annotation: Annotation) -> CGFloat {
        switch annotation.kind {
        case .rectangle, .arrow, .pixelate:
            return annotation.lineWidth
        case .text(_, _, let fontSize):
            return fontSize
        case .step(_, _, let radius):
            return radius
        }
    }

    private func annotationIndex(at point: NSPoint) -> Int? {
        annotations.indices.reversed().first { annotationHitTest(annotations[$0], at: point) }
    }

    private func annotationBounds(_ annotation: Annotation) -> NSRect {
        switch annotation.kind {
        case .rectangle(let rect), .pixelate(let rect):
            return rect
        case .arrow(let start, let end, let bend):
            return ArrowShape.bounds(start: start, end: end, bend: bend)
        case .text(let text, let origin, let fontSize):
            return textBounds(for: text, at: origin, fontSize: fontSize)
        case .step(_, let center, let radius):
            return stepBounds(center: center, radius: radius)
        }
    }

    private func annotationHitTest(_ annotation: Annotation, at point: NSPoint) -> Bool {
        switch annotation.kind {
        case .rectangle(let rect), .pixelate(let rect):
            return rect.insetBy(dx: -8, dy: -8).contains(point)
        case .arrow(let start, let end, let bend):
            let samples = ArrowShape.sampledPoints(start: start, end: end, bend: bend)
            return zip(samples, samples.dropFirst()).contains { distanceFromPoint(point, toLineSegmentStart: $0, end: $1) <= 10 }
        case .text(let text, let origin, let fontSize):
            return textBounds(for: text, at: origin, fontSize: fontSize).contains(point)
        case .step(_, let center, let radius):
            return distance(point, center) <= radius + 4
        }
    }

    private func moveAnnotation(at index: Int, to point: NSPoint, offset: NSPoint) {
        guard annotations.indices.contains(index) else { return }
        let origin = NSPoint(x: point.x - offset.x, y: point.y - offset.y)
        let annotation = annotations[index]
        switch annotation.kind {
        case .rectangle(let rect):
            annotations[index].kind = .rectangle(NSRect(origin: origin, size: rect.size))
        case .pixelate(let rect):
            annotations[index].kind = .pixelate(NSRect(origin: origin, size: rect.size))
        case .arrow(let start, let end, let bend):
            let delta = NSPoint(x: origin.x - start.x, y: origin.y - start.y)
            annotations[index].kind = .arrow(start: origin, end: NSPoint(x: end.x + delta.x, y: end.y + delta.y), bend: bend)
        case .text(let text, _, let fontSize):
            annotations[index].kind = .text(text, origin: origin, fontSize: fontSize)
        case .step(let number, _, let radius):
            annotations[index].kind = .step(number: number, center: NSPoint(x: origin.x + radius, y: origin.y + radius), radius: radius)
        }
    }

    private func moveOffset(for annotation: Annotation, at point: NSPoint) -> NSPoint {
        let origin = annotationMoveOrigin(annotation)
        return NSPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    private func annotationMoveOrigin(_ annotation: Annotation) -> NSPoint {
        switch annotation.kind {
        case .rectangle(let rect), .pixelate(let rect):
            return rect.origin
        case .arrow(let start, _, _):
            return start
        case .text(_, let origin, _):
            return origin
        case .step(_, let center, let radius):
            return NSPoint(x: center.x - radius, y: center.y - radius)
        }
    }

    private func textBounds(for text: String, at origin: NSPoint, fontSize: CGFloat) -> NSRect {
        TextAnnotationStyle.boxRect(for: text, at: origin, fontSize: fontSize)
    }

    private func stepBounds(center: NSPoint, radius: CGFloat) -> NSRect {
        NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    private func offsetKind(_ kind: Annotation.Kind, by delta: NSPoint) -> Annotation.Kind {
        switch kind {
        case .rectangle(let rect):
            return .rectangle(rect.offsetBy(dx: delta.x, dy: delta.y))
        case .pixelate(let rect):
            return .pixelate(rect.offsetBy(dx: delta.x, dy: delta.y))
        case .arrow(let start, let end, let bend):
            return .arrow(
                start: NSPoint(x: start.x + delta.x, y: start.y + delta.y),
                end: NSPoint(x: end.x + delta.x, y: end.y + delta.y),
                bend: bend
            )
        case .text(let text, let origin, let fontSize):
            return .text(text, origin: NSPoint(x: origin.x + delta.x, y: origin.y + delta.y), fontSize: fontSize)
        case .step(let number, let center, let radius):
            return .step(number: number, center: NSPoint(x: center.x + delta.x, y: center.y + delta.y), radius: radius)
        }
    }

    private func resizeHandleHit(at point: NSPoint) -> (index: Int, handle: ResizeHandle)? {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return nil }
        guard annotations[selectedAnnotationIndex].isResizable else { return nil }
        let bounds = annotationBounds(annotations[selectedAnnotationIndex])
        let handles = annotations[selectedAnnotationIndex].allowsIndependentResize
            ? ResizeHandle.allCases
            : ResizeHandle.allCases.filter(\.isCorner)
        return handles.first { handleRect(for: $0, in: bounds).contains(point) }.map { (selectedAnnotationIndex, $0) }
    }

    private func handleRect(for handle: ResizeHandle, in rect: NSRect) -> NSRect {
        let center: NSPoint
        switch handle {
        case .bottomLeft:
            center = NSPoint(x: rect.minX, y: rect.minY)
        case .bottomRight:
            center = NSPoint(x: rect.maxX, y: rect.minY)
        case .topLeft:
            center = NSPoint(x: rect.minX, y: rect.maxY)
        case .topRight:
            center = NSPoint(x: rect.maxX, y: rect.maxY)
        case .left:
            center = NSPoint(x: rect.minX, y: rect.midY)
        case .right:
            center = NSPoint(x: rect.maxX, y: rect.midY)
        case .top:
            center = NSPoint(x: rect.midX, y: rect.maxY)
        case .bottom:
            center = NSPoint(x: rect.midX, y: rect.minY)
        }
        return NSRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)
    }

    private func resizeAnnotation(at index: Int, handle: ResizeHandle, originalBounds: NSRect, from grabPoint: NSPoint, to point: NSPoint) {
        guard annotations.indices.contains(index) else { return }
        switch annotations[index].kind {
        case .rectangle:
            annotations[index].kind = .rectangle(stretchedRect(originalBounds, handle: handle, from: grabPoint, to: point))
        case .pixelate:
            annotations[index].kind = .pixelate(stretchedRect(originalBounds, handle: handle, from: grabPoint, to: point))
        case .text(let text, _, let fontSize):
            let scale = uniformResizeScale(handle: handle, originalBounds: originalBounds, to: point)
            let newFontSize = clamp(fontSize * scale, min: Annotation.minimumTextFontSize, max: Annotation.maximumTextFontSize)
            let newBounds = textBounds(for: text, at: originalBounds.origin, fontSize: newFontSize)
            let newOrigin = textOriginForResize(handle: handle, originalBounds: originalBounds, newBounds: newBounds, fontSize: newFontSize)
            annotations[index].kind = .text(text, origin: newOrigin, fontSize: newFontSize)
        case .step(let number, _, let radius):
            let scale = uniformResizeScale(handle: handle, originalBounds: originalBounds, to: point)
            let newRadius = clamp(radius * scale, min: Annotation.minimumStepRadius, max: Annotation.maximumStepRadius)
            let newBounds = rectFrom(anchor: anchorPoint(opposite: handle, in: originalBounds), handle: handle, size: NSSize(width: newRadius * 2, height: newRadius * 2))
            annotations[index].kind = .step(number: number, center: NSPoint(x: newBounds.midX, y: newBounds.midY), radius: newRadius)
        case .arrow:
            break
        }
    }

    /// Edge handles change only that axis; corners change both independently.
    /// Size follows grab-delta * stretchDragSensitivity so a small drag does not jump 1:1.
    private func stretchedRect(_ original: NSRect, handle: ResizeHandle, from grabPoint: NSPoint, to point: NSPoint) -> NSRect {
        let dx = (point.x - grabPoint.x) * Self.stretchDragSensitivity
        let dy = (point.y - grabPoint.y) * Self.stretchDragSensitivity
        var minX = original.minX
        var minY = original.minY
        var maxX = original.maxX
        var maxY = original.maxY
        switch handle {
        case .left, .topLeft, .bottomLeft:
            minX = min(original.minX + dx, maxX - 2)
        case .right, .topRight, .bottomRight:
            maxX = max(original.maxX + dx, minX + 2)
        case .top, .bottom:
            break
        }
        switch handle {
        case .bottom, .bottomLeft, .bottomRight:
            minY = min(original.minY + dy, maxY - 2)
        case .top, .topLeft, .topRight:
            maxY = max(original.maxY + dy, minY + 2)
        case .left, .right:
            break
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func uniformResizeScale(handle: ResizeHandle, originalBounds: NSRect, to point: NSPoint) -> CGFloat {
        let anchor = anchorPoint(opposite: handle, in: originalBounds)
        let originalDistance = distance(anchor, handlePoint(handle, in: originalBounds))
        guard originalDistance > 0 else { return 1 }
        let rawScale = max(0.1, distance(anchor, point) / originalDistance)
        return 1 + ((rawScale - 1) * Self.resizeDragSensitivity)
    }

    private func anchorPoint(opposite handle: ResizeHandle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .bottomLeft:
            return NSPoint(x: rect.maxX, y: rect.maxY)
        case .bottomRight:
            return NSPoint(x: rect.minX, y: rect.maxY)
        case .topLeft:
            return NSPoint(x: rect.maxX, y: rect.minY)
        case .topRight:
            return NSPoint(x: rect.minX, y: rect.minY)
        case .left:
            return NSPoint(x: rect.maxX, y: rect.midY)
        case .right:
            return NSPoint(x: rect.minX, y: rect.midY)
        case .top:
            return NSPoint(x: rect.midX, y: rect.minY)
        case .bottom:
            return NSPoint(x: rect.midX, y: rect.maxY)
        }
    }

    private func handlePoint(_ handle: ResizeHandle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .bottomLeft:
            return NSPoint(x: rect.minX, y: rect.minY)
        case .bottomRight:
            return NSPoint(x: rect.maxX, y: rect.minY)
        case .topLeft:
            return NSPoint(x: rect.minX, y: rect.maxY)
        case .topRight:
            return NSPoint(x: rect.maxX, y: rect.maxY)
        case .left:
            return NSPoint(x: rect.minX, y: rect.midY)
        case .right:
            return NSPoint(x: rect.maxX, y: rect.midY)
        case .top:
            return NSPoint(x: rect.midX, y: rect.maxY)
        case .bottom:
            return NSPoint(x: rect.midX, y: rect.minY)
        }
    }

    private func textOriginForResize(handle: ResizeHandle, originalBounds: NSRect, newBounds: NSRect, fontSize: CGFloat) -> NSPoint {
        let pad = TextAnnotationStyle.padding(for: fontSize)
        switch handle {
        case .bottomLeft:
            return NSPoint(x: originalBounds.maxX - newBounds.width + pad.width, y: originalBounds.maxY - newBounds.height + pad.height)
        case .bottomRight, .bottom:
            return NSPoint(x: originalBounds.minX + pad.width, y: originalBounds.maxY - newBounds.height + pad.height)
        case .topLeft, .left:
            return NSPoint(x: originalBounds.maxX - newBounds.width + pad.width, y: originalBounds.minY + pad.height)
        case .topRight, .top, .right:
            return NSPoint(x: originalBounds.minX + pad.width, y: originalBounds.minY + pad.height)
        }
    }

    private func rectFrom(anchor: NSPoint, handle: ResizeHandle, size: NSSize) -> NSRect {
        switch handle {
        case .bottomLeft:
            return NSRect(x: anchor.x - size.width, y: anchor.y - size.height, width: size.width, height: size.height)
        case .bottomRight:
            return NSRect(x: anchor.x, y: anchor.y - size.height, width: size.width, height: size.height)
        case .topLeft:
            return NSRect(x: anchor.x - size.width, y: anchor.y, width: size.width, height: size.height)
        case .topRight:
            return NSRect(origin: anchor, size: size)
        case .left:
            return NSRect(x: anchor.x - size.width, y: anchor.y - size.height / 2, width: size.width, height: size.height)
        case .right:
            return NSRect(x: anchor.x, y: anchor.y - size.height / 2, width: size.width, height: size.height)
        case .top:
            return NSRect(x: anchor.x - size.width / 2, y: anchor.y, width: size.width, height: size.height)
        case .bottom:
            return NSRect(x: anchor.x - size.width / 2, y: anchor.y - size.height, width: size.width, height: size.height)
        }
    }

    private func drawSelectionHighlight(for annotation: Annotation) {
        NSColor.systemBlue.setStroke()
        switch annotation.kind {
        case .rectangle(let rect):
            drawDashedRect(rect.insetBy(dx: -6, dy: -6))
            drawResizeHandles(for: rect, includingEdges: true)
        case .pixelate(let rect):
            drawDashedRect(rect.insetBy(dx: -6, dy: -6))
            drawResizeHandles(for: rect, includingEdges: true)
        case .arrow(let start, let end, let bend):
            let path = NSBezierPath()
            for point in ArrowShape.sampledPoints(start: start, end: end, bend: bend) {
                path.isEmpty ? path.move(to: point) : path.line(to: point)
            }
            path.lineWidth = 2
            path.setLineDash([6, 4], count: 2, phase: 0)
            path.stroke()
        case .text(let text, let origin, let fontSize):
            drawDashedRect(textBounds(for: text, at: origin, fontSize: fontSize))
            drawResizeHandles(for: textBounds(for: text, at: origin, fontSize: fontSize), includingEdges: false)
        case .step(_, let center, let radius):
            let bounds = stepBounds(center: center, radius: radius)
            let path = NSBezierPath(ovalIn: bounds.insetBy(dx: -6, dy: -6))
            path.lineWidth = 2
            path.setLineDash([6, 4], count: 2, phase: 0)
            path.stroke()
            drawResizeHandles(for: bounds, includingEdges: false)
        }
    }

    private func drawDashedRect(_ rect: NSRect) {
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }

    private func drawResizeHandles(for rect: NSRect, includingEdges: Bool) {
        NSColor.white.setFill()
        NSColor.systemBlue.setStroke()
        let handles = includingEdges ? ResizeHandle.allCases : ResizeHandle.allCases.filter(\.isCorner)
        for handle in handles {
            let handleRect = handleRect(for: handle, in: rect)
            let path = NSBezierPath(rect: handleRect)
            path.fill()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    class func textAttributes(color: NSColor, fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        TextAnnotationStyle.attributes(color: color, fontSize: fontSize)
    }

    class func textSize(_ text: String, fontSize: CGFloat) -> NSSize {
        TextAnnotationStyle.textSize(text, fontSize: fontSize)
    }

    /// Saves to the Desktop and returns where it landed, so callers can also
    /// put the file on the pasteboard.
    @discardableResult
    func saveToDesktop(closeAfterSave: Bool = false) -> URL? {
        commitActiveText()
        guard let data = encodedFinalImage() else { return nil }
        let desktopURL = Self.desktopDirectoryURL
        let fileName = "SC \(Self.fileTimestamp()).\(ScreenshotEncoder.fileExtension)"
        let url = desktopURL.appendingPathComponent(fileName)
        do {
            try data.write(to: url)
            if closeAfterSave {
                window?.close()
            }
            return url
        } catch {
            NSAlert.show(message: "Save failed", informativeText: error.localizedDescription)
            return nil
        }
    }

    /// Where new saves default to, matching the quick-save location.
    private static var desktopDirectoryURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
    }

    private static func fileTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd-MM-yy HH.mm.ss"
        return formatter.string(from: Date())
    }

    private func viewPoint(fromImagePoint point: NSPoint) -> NSPoint {
        let rect = imageRect
        return NSPoint(
            x: rect.minX + (point.x / baseImage.size.width) * rect.width,
            y: rect.minY + (point.y / baseImage.size.height) * rect.height
        )
    }

    /// The JPEG written by both Save and Copy, so the two always match.
    private func encodedFinalImage() -> Data? {
        guard let image = ImageRenderer.render(baseImage: baseImage, annotations: annotations) else { return nil }
        return ScreenshotEncoder.jpegData(from: image, pointSize: baseImage.size, quality: ImageQualitySettings.quality())
    }
}

private func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
    hypot(a.x - b.x, a.y - b.y)
}

func isUndoShortcut(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    return event.charactersIgnoringModifiers?.lowercased() == "z" && (modifiers.contains(.control) || modifiers.contains(.command))
}

private func clamp(_ value: CGFloat, min minimum: CGFloat, max maximum: CGFloat) -> CGFloat {
    Swift.min(Swift.max(value, minimum), maximum)
}

private func distanceFromPoint(_ point: NSPoint, toLineSegmentStart start: NSPoint, end: NSPoint) -> CGFloat {
    let dx = end.x - start.x
    let dy = end.y - start.y
    let lengthSquared = dx * dx + dy * dy
    guard lengthSquared > 0 else { return distance(point, start) }

    let t = max(CGFloat(0), min(CGFloat(1), ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
    let projection = NSPoint(x: start.x + t * dx, y: start.y + t * dy)
    return distance(point, projection)
}

extension EditorCanvasView: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView, textView === activeTextView else { return }
        sizeInlineTextToFit()
    }
}

extension EditorCanvasView: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === activeNumberField else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitActiveNumberEdit(apply: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            commitActiveNumberEdit(apply: false)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === activeNumberField else { return }
        commitActiveNumberEdit(apply: true)
    }
}

private extension EditorTool {
    /// True when this tool draws the same kind of annotation as `annotation`,
    /// i.e. a click on it means "select/move that one" rather than "draw a new
    /// one on top".
    func creates(_ annotation: Annotation) -> Bool {
        switch (self, annotation.kind) {
        case (.rectangle, .rectangle),
             (.arrow, .arrow),
             (.curve, .arrow),
             (.text, .text),
             (.pixelate, .pixelate),
             (.step, .step):
            return true
        default:
            return false
        }
    }
}

private extension Annotation {

    var isResizable: Bool {
        switch kind {
        case .rectangle, .pixelate, .text, .step:
            return true
        case .arrow:
            return false
        }
    }

    /// Boxes and pixelate can stretch on one axis; text and steps stay uniform.
    var allowsIndependentResize: Bool {
        switch kind {
        case .rectangle, .pixelate:
            return true
        case .text, .step, .arrow:
            return false
        }
    }
}

private final class MultilineCommittingTextView: NSTextView {
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}
