import AppKit
import XCTest
@testable import OneShot

final class EditorCanvasCopyTests: XCTestCase {
    private func makeCanvas() -> EditorCanvasView {
        let canvas = EditorCanvasView(image: NSImage(size: NSSize(width: 600, height: 400)))
        canvas.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        canvas.tool = .rectangle
        return canvas
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )!
    }

    private func clickOrDrag(_ canvas: EditorCanvasView, from start: NSPoint, to end: NSPoint) {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
    }

    func testCopyRightAfterDrawingDoesNotTargetTheShape() {
        let canvas = makeCanvas()
        clickOrDrag(canvas, from: NSPoint(x: 150, y: 150), to: NSPoint(x: 350, y: 350))
        XCTAssertFalse(
            canvas.copySelectedAnnotation(),
            "Cmd-C straight after drawing a box must copy the screenshot, not duplicate the box"
        )
    }

    func testClickingAShapeMakesItACopyTarget() {
        let canvas = makeCanvas()
        clickOrDrag(canvas, from: NSPoint(x: 150, y: 150), to: NSPoint(x: 350, y: 350))
        clickOrDrag(canvas, from: NSPoint(x: 250, y: 250), to: NSPoint(x: 252, y: 252))
        XCTAssertTrue(
            canvas.copySelectedAnnotation(),
            "a shape the user clicked is explicitly selected and can be copied"
        )
    }

    func testClickingEmptyCanvasClearsTheCopyTarget() {
        let canvas = makeCanvas()
        clickOrDrag(canvas, from: NSPoint(x: 150, y: 150), to: NSPoint(x: 350, y: 350))
        clickOrDrag(canvas, from: NSPoint(x: 250, y: 250), to: NSPoint(x: 252, y: 252))
        clickOrDrag(canvas, from: NSPoint(x: 150, y: 500), to: NSPoint(x: 152, y: 502))
        XCTAssertFalse(
            canvas.copySelectedAnnotation(),
            "deselecting must fall back to copying the screenshot"
        )
    }

    func testCmdCWhileTypingCopiesScreenshotUnlessTextIsHighlighted() throws {
        let canvas = makeCanvas()
        canvas.tool = .text
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 200, y: 200)))
        let textView = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        textView.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(canvas.wantsTextCopy, "typed text with nothing highlighted: Cmd-C copies the screenshot")
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(canvas.wantsTextCopy, "highlighted text: Cmd-C copies that text")
    }
}
