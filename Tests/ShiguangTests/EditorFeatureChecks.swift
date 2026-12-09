import AppKit
import AVFoundation
import CoreText
import ImageIO

private struct FeatureFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class MockAIURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw FeatureFailure(message: message) }
}

private func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw FeatureFailure(message: message) }
    return value
}

private func requestBodyData(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        data.append(buffer, count: count)
    }
    return data
}

/// A mouse event at a point in a flipped view that is not in a window.
@MainActor
private func mouseEvent(_ type: NSEvent.EventType, at viewPoint: CGPoint, in view: NSView,
                        clickCount: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(with: type,
                       location: CGPoint(x: viewPoint.x, y: view.bounds.height - viewPoint.y),
                       modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                       windowNumber: 0, context: nil, eventNumber: 0,
                       clickCount: clickCount, pressure: 1)!
}

private func keyEvent(_ keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                      isRepeat: Bool = false) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                     windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                     isARepeat: isRepeat, keyCode: keyCode)!
}

/// Polls on the main actor, so the model's own tasks run in between.
@MainActor
private func waitUntil(_ message: String, timeout: Duration = .seconds(5),
                       _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        guard clock.now < deadline else { throw FeatureFailure(message: message) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// 8-bit RGBA pixels, top row first.
private func rgbaBytes(_ image: CGImage) -> [UInt8] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

/// An opaque 320×120 image with "Hello world" and a red square. Returns the
/// glyph bounds and the square in Core Graphics pixels (origin bottom left).
private func translationFixture(background: CGColor, ink: CGColor) -> (image: CGImage, text: CGRect, square: CGRect) {
    let context = CGContext(data: nil, width: 320, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(background)
    context.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
    let square = CGRect(x: 250, y: 20, width: 40, height: 40)
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(square)
    let font = CTFontCreateWithName("Helvetica" as CFString, 22, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Hello world", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
    ]))
    let origin = CGPoint(x: 20, y: 70)
    context.textPosition = origin
    CTLineDraw(line, context)
    let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).offsetBy(dx: origin.x, dy: origin.y)
    return (context.makeImage()!, glyphs.integral, square)
}

/// What 原图翻译 asked the recognizer and Apple Translation for.
private final class ImageTranslationProbe: @unchecked Sendable {
    var blocks: [OCRTextBlock] = []
    var recognizedImages: [CGImage] = []
    var appleBatches: [ImageTranslationAppleBatch] = []
}

/// Glyph bounds of one line of text drawn at the origin.
private func glyphBounds(_ text: String, font: CTFont) -> CGRect {
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font
    ]))
    return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
}

/// Dark lines of text on an off-white card, with optional 2 px strokes such as
/// a red frame or a button border. Returns the image and each line's glyph
/// bounds in Core Graphics pixels (origin bottom left).
private func inkFixture(width: Int, height: Int, lines: [(text: String, font: CTFont, origin: CGPoint)],
                        strokes: [(rect: CGRect, color: CGColor)] = []) -> (image: CGImage, glyphs: [CGRect]) {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.98, green: 0.97, blue: 0.95, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setLineWidth(2)
    for stroke in strokes {
        context.setStrokeColor(stroke.color)
        context.stroke(stroke.rect)
    }
    let ink = CGColor(red: 0.1, green: 0.16, blue: 0.2, alpha: 1)
    var glyphs: [CGRect] = []
    for line in lines {
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): line.font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
        ]))
        context.textPosition = line.origin
        CTLineDraw(ctLine, context)
        glyphs.append(CTLineGetBoundsWithOptions(ctLine, .useGlyphPathBounds)
            .offsetBy(dx: line.origin.x, dy: line.origin.y))
    }
    return (context.makeImage()!, glyphs)
}

/// Bounds of the clearly dark pixels inside a rect, in Core Graphics pixels.
private func darkBounds(_ image: CGImage, in rect: CGRect) -> CGRect? {
    let bytes = rgbaBytes(image)
    let width = image.width, height = image.height
    var bounds = CGRect.null
    for y in max(0, Int(rect.minY))..<min(height, Int(rect.maxY.rounded(.up))) {
        for x in max(0, Int(rect.minX))..<min(width, Int(rect.maxX.rounded(.up))) {
            let offset = ((height - 1 - y) * width + x) * 4
            if Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2]) < 360 {
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
    }
    return bounds.isNull ? nil : bounds
}

@main
@MainActor
struct EditorFeatureChecks {
    static func sample(pattern: Bool = false) -> NSImage {
        let context = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        if pattern {
            for x in 0..<200 {
                context.setFillColor(CGColor(gray: x % 2 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 1, height: 100))
            }
        }
        return NSImage(cgImage: context.makeImage()!, size: CGSize(width: 200, height: 100))
    }

    static func legacyMarks() async throws {
        let mark = Mark(tool: .rectangle, points: [UnitPoint(x: 0.1, y: 0.1), UnitPoint(x: 0.5, y: 0.5)], colorHex: "E45F3C")
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mark)) as! [String: Any]
        old.removeValue(forKey: "text")
        old.removeValue(forKey: "fontSize")
        let decoded = try JSONDecoder().decode(Mark.self, from: JSONSerialization.data(withJSONObject: old))
        try require(decoded == mark, "Legacy mark history must remain readable")
        let text = Mark(tool: .text, points: [UnitPoint(x: 0.2, y: 0.3)], colorHex: "111111",
                        text: "中文 + Text", fontSize: 0.04, lineWidth: 0.008,
                        arrowDoubleHeaded: true, textPresentation: .highlighted,
                        maskStyle: .blur, maskStrength: .strong,
                        spotlightStrength: .deep)
        let roundTrip = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(text))
        try require(roundTrip == text, "Advanced annotation styles must survive history round trips")
    }

    static func annotationPointSizes() async throws {
        let suite = "Shiguang.AnnotationPointSizeChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        try require(model.markLineWidthPoints == AnnotationSizeMetrics.defaultLineWidthPoints &&
                    model.numberSizePoints == AnnotationSizeMetrics.defaultNumberSizePoints &&
                    model.textFontSize == 20 &&
                    model.maskSizePoints == AnnotationSizeMetrics.defaultMaskSizePoints,
                    "Annotation controls must start from explicit point sizes")

        try require(AnnotationSizeMetrics.clampedPoints(
            from: " 12 pt ", within: AnnotationSizeMetrics.lineWidthRange
        ) == 12, "Manual point-size input must accept an optional pt suffix")
        try require(AnnotationSizeMetrics.clampedPoints(
            from: "120", within: AnnotationSizeMetrics.lineWidthRange
        ) == AnnotationSizeMetrics.lineWidthRange.upperBound,
                    "Manual point-size input must clamp values above the range")
        try require(AnnotationSizeMetrics.clampedPoints(
            from: "0", within: AnnotationSizeMetrics.numberSizeRange
        ) == AnnotationSizeMetrics.numberSizeRange.lowerBound,
                    "Manual point-size input must clamp values below the range")
        try require(AnnotationSizeMetrics.clampedPoints(
            from: "not-a-size", within: AnnotationSizeMetrics.textSizeRange
        ) == nil, "Manual point-size input must reject non-numeric text")

        let sourceSize = CGSize(width: 400, height: 200)
        let lineFraction = AnnotationSizeMetrics.fraction(points: 4, imageSize: sourceSize)
        let maskFraction = AnnotationSizeMetrics.fraction(points: 24, imageSize: sourceSize)
        try require(abs(lineFraction * Double(sourceSize.height) - 4) < 0.0001 &&
                    abs(maskFraction * Double(sourceSize.height) - 24) < 0.0001,
                    "Point sizes must convert to image fractions without changing their value")

        let mosaic = Mark(tool: .mosaic,
                          points: [UnitPoint(x: 0.1, y: 0.1), UnitPoint(x: 0.5, y: 0.5)],
                          colorHex: "111111", maskStyle: .pixel,
                          maskStrength: .medium, maskSize: maskFraction)
        let roundTrip = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(mosaic))
        try require(roundTrip == mosaic, "Point-based mosaic sizes must survive history round trips")

        let image = sample()
        func linePixels(points: Double) -> Int {
            let mark = Mark(tool: .line,
                            points: [UnitPoint(x: 0.2, y: 0.5), UnitPoint(x: 0.8, y: 0.5)],
                            colorHex: "E45F3C",
                            lineWidth: AnnotationSizeMetrics.fraction(points: points, imageSize: image.size))
            let bitmap = NSBitmapImageRep(data: ImageRenderer.render(image, marks: [mark]).pngData!)!
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.redComponent > 0.65 && color.greenComponent < 0.55 && color.blueComponent < 0.55 {
                        count += 1
                    }
                }
            }
            return count
        }
        let thin = linePixels(points: 2)
        let thick = linePixels(points: 8)
        try require(thin > 0 && thick > thin + 500,
                    "Changing line width in points must visibly change the rendered stroke")

        func numberPixels(points: Double) -> Int {
            let fraction = AnnotationSizeMetrics.fraction(points: points, imageSize: image.size)
            let mark = Mark(tool: .number, points: [UnitPoint(x: 0.5, y: 0.5)],
                            colorHex: "E45F3C", text: "1",
                            lineWidth: fraction, numberSize: fraction)
            let bitmap = NSBitmapImageRep(data: ImageRenderer.render(image, marks: [mark]).pngData!)!
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.redComponent > 0.65 && color.greenComponent < 0.55 && color.blueComponent < 0.55 {
                        count += 1
                    }
                }
            }
            return count
        }
        let smallNumber = numberPixels(points: 8)
        let largeNumber = numberPixels(points: 24)
        try require(smallNumber > 0 && largeNumber > smallNumber * 4,
                    "Number marker size must scale directly with its point value")
        let number = Mark(tool: .number, points: [UnitPoint(x: 0.5, y: 0.5)],
                          colorHex: "111111", text: "1", numberSize: 0.024)
        let decodedNumber = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(number))
        try require(decodedNumber == number,
                    "Number marker point sizes must survive history round trips")
    }

    static func annotationMarksCanBeMoved() async throws {
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240))

        let original = Mark(
            tool: .arrow,
            points: [UnitPoint(x: 0.2, y: 0.2), UnitPoint(x: 0.7, y: 0.6)],
            colorHex: "E45F3C"
        )
        var moved: Mark?
        var beganEditing = false
        var finishedEditing = false
        canvas.onBeginMarkEdit = { id in beganEditing = id == original.id }
        canvas.onUpdateMark = { moved = $0 }
        canvas.onFinishMarkEdit = { finishedEditing = true }
        canvas.configure(
            image: sample(),
            marks: [original],
            tool: .arrow,
            color: "E45F3C",
            zoom: 1,
            resetID: UUID(),
            movesWindow: false,
            enabled: true
        )

        func event(_ type: NSEvent.EventType, viewPoint: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: CGPoint(x: viewPoint.x, y: canvas.bounds.height - viewPoint.y),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )!
        }

        let midpoint = CGPoint(x: 145, y: 105)
        let destination = CGPoint(x: 185, y: 130)
        canvas.mouseDown(with: event(.leftMouseDown, viewPoint: midpoint))
        canvas.mouseDragged(with: event(.leftMouseDragged, viewPoint: destination))
        canvas.mouseUp(with: event(.leftMouseUp, viewPoint: destination))

        let updated = try requireValue(moved, "Dragging an existing arrow must update its position")
        try require(updated.id == original.id, "Moving an annotation must preserve its identity")
        try require(abs(updated.points[0].x - original.points[0].x) > 0.05 &&
                    abs(updated.points[0].y - original.points[0].y) > 0.05,
                    "Dragging an existing arrow must move both endpoints")
        try require(beganEditing && finishedEditing,
                    "Moving an annotation must register one undoable edit")

        let textMark = Mark(tool: .text, points: [UnitPoint(x: 0.2, y: 0.3)],
                            colorHex: "111111", text: "测试文字", fontSize: 0.2)
        moved = nil
        beganEditing = false
        finishedEditing = false
        canvas.onBeginMarkEdit = { id in beganEditing = id == textMark.id }
        canvas.onFinishMarkEdit = { finishedEditing = true }
        canvas.configure(
            image: sample(),
            marks: [textMark],
            tool: .text,
            color: "111111",
            zoom: 1,
            resetID: UUID(),
            movesWindow: false,
            enabled: true
        )
        canvas.mouseDown(with: event(.leftMouseDown, viewPoint: CGPoint(x: 105, y: 103)))
        canvas.mouseDragged(with: event(.leftMouseDragged, viewPoint: CGPoint(x: 145, y: 123)))
        canvas.mouseUp(with: event(.leftMouseUp, viewPoint: CGPoint(x: 145, y: 123)))
        let movedText = try requireValue(moved, "Dragging existing text must update its position")
        try require(movedText.id == textMark.id && movedText.text == textMark.text,
                    "Moving text must preserve its content")
        try require(beganEditing && finishedEditing,
                    "Moving text must register one undoable edit")
    }

    /// Selected marks can be deleted, nudged, restyled and re-edited, as in
    /// CleanShot X, Snipaste and PixPin. The canvas is the 320x240 fixture
    /// whose 200x100 image is drawn at (12, 46, 296, 148).
    static func selectedAnnotationEditing() async throws {
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        // Reuse one image: a new image counts as a new capture and clears the selection.
        let image = sample()
        let resetID = UUID()
        let rectangle = Mark(tool: .rectangle,
                             points: [UnitPoint(x: 0.2, y: 0.2), UnitPoint(x: 0.5, y: 0.6)],
                             colorHex: "E45F3C",
                             lineWidth: AnnotationSizeMetrics.fraction(points: 4, imageSize: image.size))
        var marks = [rectangle]
        var began: [UUID] = []
        var finished = 0
        var updates: [Mark] = []
        var deleted: [UUID] = []
        var created: [Mark] = []
        var selected: [(Mark, CGSize)] = []
        canvas.onBeginMarkEdit = { began.append($0) }
        canvas.onUpdateMark = { mark in
            updates.append(mark)
            if let index = marks.firstIndex(where: { $0.id == mark.id }) { marks[index] = mark }
        }
        canvas.onFinishMarkEdit = { finished += 1 }
        canvas.onDeleteMark = { id in deleted.append(id); marks.removeAll { $0.id == id } }
        canvas.onMark = { created.append($0); marks.append($0) }
        canvas.onSelectMark = { selected.append(($0, $1)) }
        func configure(tool: MarkTool = .pointer, color: String = "E45F3C", lineWidth: Double = 4,
                       numberSize: Double = AnnotationSizeMetrics.defaultNumberSizePoints) {
            canvas.configure(image: image, marks: marks, tool: tool, color: color, zoom: 1,
                             resetID: resetID, movesWindow: false, enabled: true,
                             lineWidthPoints: lineWidth, numberSizePoints: numberSize)
        }
        func click(_ point: CGPoint, count: Int = 1) {
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas, clickCount: count))
            canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas, clickCount: count))
        }

        configure()
        click(CGPoint(x: 115, y: 105))
        try require(selected.count == 1 && selected[0].0.id == rectangle.id &&
                    selected[0].1 == image.size && updates.isEmpty,
                    "Clicking a mark must select it and report its image size without editing it")

        canvas.keyDown(with: keyEvent(124))
        canvas.keyDown(with: keyEvent(124, isRepeat: true))
        var moved = try requireValue(updates.last, "The arrow keys must move the selected mark")
        try require(abs(moved.points[0].x - 0.21) < 0.0001 && abs(moved.points[1].x - 0.51) < 0.0001 &&
                    moved.points[0].y == 0.2 && moved.id == rectangle.id,
                    "Each arrow press must move the selected mark by one image point")
        try require(began == [rectangle.id] && finished == 2,
                    "Holding an arrow key must register a single undo step")
        canvas.keyDown(with: keyEvent(125, modifiers: .shift))
        moved = try requireValue(updates.last, "Shift-arrow must move the selected mark")
        try require(abs(moved.points[0].y - 0.3) < 0.0001 && abs(moved.points[0].x - 0.21) < 0.0001,
                    "Shift-arrow must move the selected mark by ten image points, and down must move down")
        try require(began.count == 2, "A new arrow press must register another undo step")

        configure(color: "3F7EE0")
        try await Task.sleep(for: .milliseconds(50))
        let recolored = try requireValue(updates.last, "Changing the color must restyle the selected mark")
        try require(recolored.colorHex == "3F7EE0" && recolored.lineWidth == rectangle.lineWidth &&
                    recolored.points == moved.points,
                    "Changing the color must restyle only the color of the selected mark")
        configure(color: "3F7EE0", lineWidth: 10)
        try await Task.sleep(for: .milliseconds(50))
        let thicker = try requireValue(updates.last, "Changing the line width must restyle the selected mark")
        try require(thicker.colorHex == "3F7EE0" &&
                    thicker.lineWidth == AnnotationSizeMetrics.fraction(points: 10, imageSize: image.size),
                    "Changing the line width must keep the newly chosen color")
        let restyleCount = updates.count
        configure(color: "3F7EE0", lineWidth: 10)
        try await Task.sleep(for: .milliseconds(50))
        try require(updates.count == restyleCount, "Reconfiguring with the same style must not rewrite the mark")

        canvas.keyDown(with: keyEvent(51))
        try require(deleted == [rectangle.id] && marks.isEmpty,
                    "Delete must remove the selected mark")
        let afterDelete = updates.count
        canvas.keyDown(with: keyEvent(124))
        try require(updates.count == afterDelete, "The arrow keys must not move a deleted mark")

        let text = Mark(tool: .text, points: [UnitPoint(x: 0.2, y: 0.3)], colorHex: "111111",
                        text: "Before", fontSize: 0.2)
        marks = [text]
        configure()
        click(CGPoint(x: 105, y: 103))
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: CGPoint(x: 105, y: 103), in: canvas, clickCount: 2))
        let field = try requireValue(canvas.subviews.compactMap { $0 as? NSTextField }.first,
                                     "Double-clicking text must reopen it for editing")
        try require(field.stringValue == "Before", "The edit field must start with the current text")
        field.stringValue = "After"
        canvas.commitPendingText()
        let edited = try requireValue(updates.last, "Committing edited text must update the mark")
        try require(edited.id == text.id && edited.text == "After" && edited.fontSize == text.fontSize &&
                    marks.count == 1 && created.isEmpty,
                    "Editing text must keep the same mark instead of adding another one")

        let one = Mark(tool: .number, points: [UnitPoint(x: 0.1, y: 0.5)], colorHex: "E45F3C", text: "1")
        let three = Mark(tool: .number, points: [UnitPoint(x: 0.3, y: 0.5)], colorHex: "E45F3C", text: "3")
        marks = [one, three]
        configure(tool: .number)
        click(CGPoint(x: 249, y: 164))
        try require(created.last?.text == "4",
                    "A new number must follow the highest number, so a deletion never causes duplicates")
    }

    /// Selecting a mark copies its style into the toolbar so its controls
    /// show, and then change, that mark.
    static func selectingMarkAdoptsItsStyle() async throws {
        let suite = "Shiguang.AdoptStyleChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        let image = sample()
        model.acceptImage(image, title: "Adopt", inlineRect: CGRect(x: 0, y: 0, width: 200, height: 100))
        let arrow = Mark(tool: .arrow, points: [UnitPoint(x: 0.2, y: 0.2), UnitPoint(x: 0.7, y: 0.6)],
                         colorHex: "3F7EE0",
                         lineWidth: AnnotationSizeMetrics.fraction(points: 9, imageSize: image.size),
                         arrowDoubleHeaded: true)
        model.addMark(arrow)
        model.tool = .rectangle
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        canvas.bindAnnotationEditing(to: model)
        let resetID = UUID()
        func configure() {
            canvas.configure(image: image, marks: model.marks, tool: model.tool, color: model.markColor,
                             zoom: 1, resetID: resetID, movesWindow: false, enabled: true,
                             filledShapes: model.fillShapes, lineWidthPoints: model.markLineWidthPoints,
                             numberSizePoints: model.numberSizePoints,
                             arrowDoubleHeaded: model.arrowDoubleHeaded)
        }
        configure()
        let point = CGPoint(x: 145, y: 105)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas))
        try require(model.markColor == "3F7EE0" && model.markLineWidthPoints == 9 &&
                    model.arrowDoubleHeaded && model.tool == .arrow,
                    "Selecting a mark must show its color, size and tool in the toolbar")
        configure()
        try await Task.sleep(for: .milliseconds(50))
        try require(model.marks == [arrow],
                    "Showing a selected mark's style must not rewrite the mark")
        model.markColor = "58B75B"
        configure()
        try await Task.sleep(for: .milliseconds(50))
        try require(model.marks.first?.colorHex == "58B75B" && model.marks.first?.lineWidth == arrow.lineWidth,
                    "Choosing a color while a mark is selected must recolor it")
        model.undo()
        try require(model.marks == [arrow], "Restyling a selected mark must be undoable")

        model.tool = .picker
        model.applyPickedColor("111111")
        try require(model.markColor == "111111" && model.tool == .arrow,
                    "The eyedropper must return to the tool it was opened from")
    }

    /// Hovering a mark that a click would pick up shows an edit pointer, so
    /// it is clear the mark can be edited. The canvas is the 320x240 fixture
    /// whose 200x100 image is drawn at (12, 46, 296, 148).
    static func hoveringMarksShowsEditPointer() async throws {
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let image = sample()
        let resetID = UUID()
        let arrow = Mark(tool: .arrow, points: [UnitPoint(x: 0.2, y: 0.2), UnitPoint(x: 0.7, y: 0.6)],
                         colorHex: "E45F3C")
        let box = Mark(tool: .rectangle, points: [UnitPoint(x: 0.8, y: 0.7), UnitPoint(x: 0.95, y: 0.9)],
                       colorHex: "E45F3C")
        let label = Mark(tool: .text, points: [UnitPoint(x: 0.05, y: 0.75)], colorHex: "111111",
                         text: "Hi", fontSize: 0.2)
        var selections = 0
        var updates: [Mark] = []
        canvas.onSelectMark = { _, _ in selections += 1 }
        canvas.onUpdateMark = { updates.append($0) }
        func configure(_ tool: MarkTool, enabled: Bool = true) {
            canvas.configure(image: image, marks: [arrow, box, label], tool: tool, color: "E45F3C",
                             zoom: 1, resetID: resetID, movesWindow: false, enabled: enabled)
        }

        configure(.pointer)
        let expected: [(CGPoint, NativeImageCanvas.PointerTarget, String)] = [
            (CGPoint(x: 290, y: 60), .tool, "empty canvas"),
            (CGPoint(x: 145, y: 105), .mark, "the middle of an arrow"),
            (CGPoint(x: 219, y: 135), .handle(.right), "an arrow's tip"),
            (CGPoint(x: 71, y: 76), .handle(.left), "an arrow's tail"),
            (CGPoint(x: 249, y: 150), .handle(.topLeft), "a rectangle's top-left corner"),
            (CGPoint(x: 293, y: 179), .handle(.bottomRight), "a rectangle's bottom-right corner"),
            (CGPoint(x: 271, y: 164), .mark, "inside a rectangle"),
            (CGPoint(x: 40, y: 170), .mark, "text")
        ]
        for (point, target, place) in expected {
            let shown = canvas.pointerTarget(at: point)
            try require(shown == target, "Hovering \(place) must show \(target), not \(shown)")
        }
        try require(canvas.cursor(for: .mark) === NativeImageCanvas.moveCursor,
                    "Editable marks must show the move pointer")

        // Lines follow their angle in 45° steps; view coordinates are flipped.
        let compass: [(CGPoint, NSCursor.FrameResizePosition)] = [
            (CGPoint(x: 10, y: 0), .right), (CGPoint(x: 10, y: -10), .topRight),
            (CGPoint(x: 0, y: -10), .top), (CGPoint(x: -10, y: -10), .topLeft),
            (CGPoint(x: -10, y: 0), .left), (CGPoint(x: -10, y: 10), .bottomLeft),
            (CGPoint(x: 0, y: 10), .bottom), (CGPoint(x: 10, y: 10), .bottomRight)
        ]
        for (end, position) in compass {
            let shown = NativeImageCanvas.resizePosition(from: .zero, to: end, corner: false)
            try require(shown == position, "A line end toward \(end) must show \(position), not \(shown)")
        }

        // The pointer must tell the truth: it changes exactly where a click
        // picks up a mark instead of starting a new one.
        configure(.arrow)
        for x in stride(from: 4.0, through: 316.0, by: 6.0) {
            for y in stride(from: 4.0, through: 236.0, by: 6.0) {
                let point = CGPoint(x: x, y: y)
                let target = canvas.pointerTarget(at: point)
                let before = selections
                canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas))
                canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas))
                try require((target != .tool) == (selections > before),
                            "The pointer at \(point) shows \(target), but a click there does otherwise")
            }
        }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: CGPoint(x: 219, y: 135), in: canvas))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: CGPoint(x: 239, y: 175), in: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: CGPoint(x: 239, y: 175), in: canvas))
        let reshaped = try requireValue(updates.last, "Dragging an arrow's tip must reshape it")
        try require(reshaped.points.first == arrow.points.first && reshaped.points.last != arrow.points.last,
                    "Where the resize pointer shows, dragging must move only that end")

        configure(.picker)
        try require(canvas.pointerTarget(at: CGPoint(x: 145, y: 105)) == .tool,
                    "The eyedropper samples colors, so marks must keep its pointer")
        configure(.arrow, enabled: false)
        try require(canvas.pointerTarget(at: CGPoint(x: 145, y: 105)) == .tool,
                    "A busy canvas must not offer to edit marks")

        // The custom pointer must actually draw: black arrows, white outline.
        let cursor = NativeImageCanvas.moveCursor
        try require(cursor.image.size == NSSize(width: 28, height: 28) &&
                    cursor.hotSpot == NSPoint(x: 14, y: 14),
                    "The move pointer's hot spot must be its center")
        let bitmap = try requireValue(
            NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 56, pixelsHigh: 56, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            "A bitmap for the move pointer")
        bitmap.size = cursor.image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        cursor.image.draw(in: NSRect(origin: .zero, size: cursor.image.size))
        NSGraphicsContext.restoreGraphicsState()
        func pixel(_ x: Int, _ y: Int) -> (white: CGFloat, alpha: CGFloat) {
            let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) ?? .clear
            return (color.redComponent, color.alphaComponent)
        }
        // 2x pixels: the shafts cross at the center, and the right shaft's
        // white outline runs 0.75-2 pt above its middle.
        let middle = pixel(28, 28), outline = pixel(34, 25), outside = pixel(2, 2)
        try require(middle.alpha > 0.9 && middle.white < 0.2 && outline.alpha > 0.9 && outline.white > 0.8 &&
                    outside.alpha < 0.05,
                    "The move pointer must draw black arrows with a white outline (got \(middle), \(outline), \(outside))")
    }

    /// The eyedropper must sample the pixel under the pointer.
    static func eyedropperSamplesClickedPixel() async throws {
        let context = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Core Graphics puts y = 0 at the bottom: red fills the top half.
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 50, width: 200, height: 50))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 50))
        let image = NSImage(cgImage: context.makeImage()!, size: CGSize(width: 200, height: 100))
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var picked: [String] = []
        canvas.onColorPick = { picked.append($0) }
        canvas.configure(image: image, marks: [], tool: .picker, color: "E45F3C", zoom: 1,
                         resetID: UUID(), movesWindow: false, enabled: true)
        for point in [CGPoint(x: 160, y: 60), CGPoint(x: 160, y: 180)] {
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas))
            canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas))
        }
        func channels(_ hex: String) -> (red: Int, blue: Int) {
            (Int(hex.prefix(2), radix: 16) ?? -1, Int(hex.suffix(2), radix: 16) ?? -1)
        }
        try require(picked.count == 2, "Each eyedropper click must report a color")
        let top = channels(picked[0]), bottom = channels(picked[1])
        try require(top.red > 200 && top.blue < 60 && bottom.blue > 200 && bottom.red < 60,
                    "The eyedropper must sample the pixel under the pointer, not its mirror image (got \(picked))")
    }

    /// Text size is stored against the image height, which is what the
    /// renderer uses; portrait captures used to draw text twice too large.
    static func textSizeMatchesPointsInPortraitImages() async throws {
        let context = CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        let portrait = NSImage(cgImage: context.makeImage()!, size: CGSize(width: 100, height: 200))
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 240, height: 320))
        var created: Mark?
        canvas.onMark = { created = $0 }
        canvas.configure(image: portrait, marks: [], tool: .text, color: "111111", zoom: 1,
                         resetID: UUID(), movesWindow: false, enabled: true, textFontSize: 20)
        let point = CGPoint(x: 100, y: 120)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas))
        let field = try requireValue(canvas.subviews.compactMap { $0 as? NSTextField }.first,
                                     "The text tool must open a text field")
        field.stringValue = "Size"
        canvas.commitPendingText()
        let mark = try requireValue(created, "Committing text must add a text mark")
        let fraction = try requireValue(mark.fontSize, "Text marks must store their size")
        try require(abs(fraction * 200 - 20) < 0.0001,
                    "20 pt text in a portrait image must render 20 pt tall, not scale with the width")
        try require(AnnotationSizeMetrics.points(fromFraction: fraction, base: 200,
                                                 within: AnnotationSizeMetrics.textSizeRange) == 20,
                    "A stored text size must convert back to the same toolbar value")
    }

    /// Status-menu items show the registered global shortcuts natively.
    static func menuKeyEquivalents() async throws {
        func equivalent(_ key: String) -> String { HotkeySettings(key: key).menuKeyEquivalent }
        func scalar(_ value: Int) -> String { String(Character(UnicodeScalar(UInt32(value))!)) }
        try require(equivalent("S") == "s" && equivalent("1") == "1" && equivalent("/") == "/",
                    "Character keys must use their lowercase character")
        try require(equivalent("Space") == " " && equivalent("↩") == "\r" && equivalent("Esc") == "\u{1b}",
                    "Named keys must use the characters NSMenuItem expects")
        try require(equivalent("F5") == scalar(NSF5FunctionKey) && equivalent("F19") == scalar(NSF19FunctionKey) &&
                    equivalent("←") == scalar(NSLeftArrowFunctionKey) &&
                    equivalent("⌦") == scalar(NSDeleteFunctionKey),
                    "Function and arrow keys must use their function-key code points")
    }

    /// Toolbar style popovers become the key window as soon as they open.
    /// Editing keys must still reach the canvas, and letters typed while a
    /// text mark is open must never trigger the tool shortcuts.
    static func toolbarPopoverKeysReachCanvas() async throws {
        func route(_ key: UInt16, _ flags: NSEvent.ModifierFlags = [], field: Bool = false,
                   text: Bool = false) -> NativeImageCanvas.PopoverKeyRoute {
            NativeImageCanvas.popoverKeyRoute(keyCode: key, modifiers: flags,
                                              popoverIsEditingText: field, canvasIsEditingText: text)
        }
        // Delete, Forward Delete, arrows, Return, Enter, "1" and "o".
        for key: UInt16 in [51, 117, 123, 124, 125, 126, 36, 76, 18, 31] {
            try require(route(key) == .canvas, "Key \(key) in a style popover must reach the canvas")
        }
        try require(route(124, .shift) == .canvas, "Shift-arrow must still nudge the selected mark")
        try require(route(53) == .popover && route(48) == .popover && route(49) == .popover,
                    "Esc must close the popover; Tab and Space keep keyboard navigation")
        try require(route(51, .command) == .popover && route(18, .option) == .popover &&
                    route(18, .control) == .popover,
                    "Modified keys are not canvas editing keys")
        try require(route(51, field: true) == .popover && route(123, field: true) == .popover &&
                    route(36, field: true) == .popover,
                    "Typing a pt value must keep every key in the popover")
        try require(route(17, text: true) == .openText && route(49, text: true) == .openText &&
                    route(51, text: true) == .openText && route(19, .option, text: true) == .openText,
                    "Typing must continue in an open text mark, never trigger tool shortcuts")
        try require(route(9, .command, text: true) == .popover && route(53, text: true) == .popover,
                    "Command shortcuts and Esc are not typed into the text mark")
    }

    /// Number keys follow the toolbar, so the n-th button is key n.
    static func toolShortcutsFollowToolbarOrder() async throws {
        let picked = (1...9).map { MarkTool.forShortcut(String($0)) }
        try require(picked == MarkTool.toolbarOrder.map { Optional($0) },
                    "Keys 1–9 must pick the toolbar tools in order (got \(picked))")
        try require(MarkTool.forShortcut("0") == nil &&
                    MarkTool.forShortcut("10") == nil &&
                    MarkTool.forShortcut("a") == nil,
                    "Other keys must not pick a tool")
        try require(!picked.contains(.highlighter),
                    "No number key may select a tool that is not shown in the toolbar")
    }

    /// The text box starts at its placeholder's width and grows while
    /// typing, instead of opening as a fixed 360 pt box.
    static func textFieldGrowsWithContent() async throws {
        // A 224 x 124 canvas shows the 200 x 100 sample at 1:1 (12 pt inset).
        let canvas = NativeImageCanvas(frame: NSRect(x: 0, y: 0, width: 224, height: 124))
        canvas.configure(image: sample(), marks: [], tool: .text, color: "111111", zoom: 1,
                         resetID: UUID(), movesWindow: false, enabled: true)
        let point = CGPoint(x: 20, y: 20)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: canvas))
        let field = try requireValue(canvas.subviews.compactMap { $0 as? NSTextField }.first,
                                     "Clicking with the text tool must open a text field")
        let empty = field.frame.width
        let available = canvas.bounds.maxX - field.frame.minX
        try require(empty > 40 && empty < available - 40,
                    "An empty text box must fit its placeholder, not fill the canvas (\(empty) of \(available))")
        field.stringValue = String(repeating: "Wide label ", count: 4)
        canvas.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try require(field.frame.width > empty && field.frame.width <= available,
                    "The text box must grow with its text up to the canvas edge")
        canvas.commitPendingText()
    }

    static func textPixels() async throws {
        let text = Mark(tool: .text, points: [UnitPoint(x: 0.1, y: 0.1)], colorHex: "111111", text: "TEXT", fontSize: 0.2)
        let bitmap = NSBitmapImageRep(data: ImageRenderer.render(sample(), marks: [text]).pngData!)!
        var topInk = 0, bottomInk = 0
        for x in 0..<200 {
            for y in 0..<100 {
                let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                if color.redComponent < 0.5 {
                    if y < 50 { topInk += 1 } else { bottomInk += 1 }
                }
            }
        }
        try require(topInk > 80 && bottomInk == 0, "Text must be visible at its top-left image coordinates")
        try require(bitmap.pixelsWide == 200 && bitmap.pixelsHigh == 100, "Annotations must retain original dimensions")
    }

    static func mosaicPixels() async throws {
        let original = sample(pattern: true)
        let mark = Mark(tool: .mosaic, points: [UnitPoint(x: 0.1, y: 0.1), UnitPoint(x: 0.5, y: 0.4)], colorHex: "111111")
        let bitmap = NSBitmapImageRep(data: ImageRenderer.render(original, marks: [mark]).pngData!)!
        let input = NSBitmapImageRep(data: original.pngData!)!
        func red(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
            image.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!.redComponent
        }
        try require(abs(red(bitmap, 24, 20) - red(bitmap, 25, 20)) < 0.02, "Mosaic must remove the original stripe detail")
        try require(abs(red(bitmap, 24, 20) - red(input, 24, 20)) +
                    abs(red(bitmap, 25, 20) - red(input, 25, 20)) > 0.5, "Mosaic must change covered pixels")
        try require(abs(red(bitmap, 24, 80) - red(input, 24, 80)) < 0.02 &&
                    abs(red(bitmap, 25, 80) - red(input, 25, 80)) < 0.02, "Pixels outside the mosaic must remain intact")
    }

    static func advancedAnnotationStyles() async throws {
        let single = Mark(tool: .arrow,
                          points: [UnitPoint(x: 0.2, y: 0.5), UnitPoint(x: 0.8, y: 0.5)],
                          colorHex: "111111", lineWidth: 0.008)
        var double = single
        double.arrowDoubleHeaded = true
        func bitmap(_ mark: Mark) -> NSBitmapImageRep {
            let bitmap = NSBitmapImageRep(data: ImageRenderer.render(sample(), marks: [mark]).pngData!)!
            return bitmap
        }
        let singleBitmap = bitmap(single), doubleBitmap = bitmap(double)
        func spreadAtStart(_ image: NSBitmapImageRep) -> Int {
            (40..<55).reduce(0) { count, x in
                count + (40..<60).filter { y in
                    abs(y - 50) > 3 &&
                        image.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!.redComponent < 0.35
                }.count
            }
        }
        try require(spreadAtStart(doubleBitmap) > spreadAtStart(singleBitmap) + 10,
                    "Double-headed arrows must add a visible head at the start and end")

        let spotlight = Mark(tool: .spotlight,
                             points: [UnitPoint(x: 0.25, y: 0.2), UnitPoint(x: 0.75, y: 0.8)],
                             colorHex: "111111", spotlightStrength: .deep)
        let spotlightBitmap = NSBitmapImageRep(data: ImageRenderer.render(sample(), marks: [spotlight]).pngData!)!
        let outside = spotlightBitmap.colorAt(x: 10, y: 50)!.usingColorSpace(.deviceRGB)!.redComponent
        let inside = spotlightBitmap.colorAt(x: 100, y: 50)!.usingColorSpace(.deviceRGB)!.redComponent
        try require(outside < 0.55 && inside > 0.92,
                    "Spotlight must dim outside the selected region while preserving the focus area")
    }

    static func fixedAspectSelection() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let drawn = CaptureSelectionGeometry.selectionRect(
            from: CGPoint(x: 100, y: 100), to: CGPoint(x: 500, y: 300),
            bounds: bounds, aspectRatio: 1
        )
        try require(abs(drawn.width - drawn.height) < 0.01 && abs(drawn.width - 400) < 0.01,
                    "Fixed-ratio selection must use the dominant drag distance without distorting the ratio")
        let portrait = CaptureSelectionGeometry.selectionRect(
            from: CGPoint(x: 100, y: 100), to: CGPoint(x: 100, y: 500),
            bounds: bounds, aspectRatio: 9.0 / 16.0
        )
        try require(abs(portrait.width / portrait.height - 9.0 / 16.0) < 0.001 &&
                    abs(portrait.height - 400) < 0.01,
                    "Portrait ratios must follow a vertical drag instead of collapsing to the minimum width")
        let resized = CaptureSelectionGeometry.resized(
            CGRect(x: 100, y: 100, width: 400, height: 225),
            handle: .right, delta: CGSize(width: 100, height: 0),
            bounds: bounds, aspectRatio: 16.0 / 9.0
        )
        try require(abs(resized.width / resized.height - 16.0 / 9.0) < 0.001 &&
                    bounds.contains(resized),
                    "Aspect-locked handle resizing must preserve the selected ratio inside the screen")
        let edgeResized = CaptureSelectionGeometry.resized(
            CGRect(x: 250, y: 200, width: 300, height: 300),
            handle: .top, delta: CGSize(width: 0, height: -80),
            bounds: bounds, aspectRatio: 1
        )
        try require(abs(edgeResized.width - edgeResized.height) < 0.01 &&
                    edgeResized.width > 150 && bounds.contains(edgeResized),
                    "Dragging a side handle with a locked ratio must resize proportionally instead of collapsing")
        let fitted = CaptureSelectionGeometry.fittedToAspect(
            CGRect(x: 900, y: 650, width: 200, height: 100),
            aspectRatio: 1, bounds: bounds
        )
        try require(abs(fitted.width - fitted.height) < 0.01 && bounds.contains(fitted),
                    "Switching to a fixed ratio must refit the current selection on screen")
    }

    static func zoomGeometry() async throws {
        let image = CGSize(width: 1400, height: 900), size = CGSize(width: 700, height: 500)
        var viewport = CanvasViewport(zoom: 2)
        let anchor = CGPoint(x: 400, y: 300)
        let before = viewport.imageRect(image: image, viewport: size)
        let unit = CGPoint(x: (anchor.x - before.minX) / before.width, y: (anchor.y - before.minY) / before.height)
        viewport.setZoom(3, anchor: anchor, image: image, viewport: size)
        let after = viewport.imageRect(image: image, viewport: size)
        try require(abs(after.minX + unit.x * after.width - anchor.x) < 0.001 &&
                    abs(after.minY + unit.y * after.height - anchor.y) < 0.001, "Wheel zoom must preserve the point under the cursor")
        viewport.setZoom(100, anchor: anchor, image: image, viewport: size)
        try require(viewport.zoom == 8, "Zoom must stop at the upper bound")
        viewport.setZoom(0.01, anchor: anchor, image: image, viewport: size)
        try require(viewport.zoom == 0.25, "Zoom must stop at the lower bound")
        viewport.offset = CGPoint(x: 60, y: 40)
        viewport.constrain(image: image, viewport: size)
        try require(viewport.offset == CGPoint(x: 60, y: 40), "Small images must remain draggable")
        viewport.offset = CGPoint(x: 10000, y: 10000)
        viewport.constrain(image: image, viewport: size)
        try require(viewport.imageRect(image: image, viewport: size).intersects(CGRect(origin: .zero, size: size)),
                    "Dragging must keep part of the image reachable")
    }

    static func editorActions() async throws {
        let suite = "Shiguang.EditorFeatureChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        defaults.set(false, forKey: "keepHistory")
        let model = AppModel(historyDirectory: folder,
                             permission: ScreenCapturePermission(preflight: { false }, request: { false }),
                             preferences: defaults, recognizeImage: { _ in
            try await Task.sleep(for: .milliseconds(30))
            return "Hello world"
        })
        model.acceptImage(sample(), title: "Fixture")
        model.acceptDraft()
        model.translateImage()
        try await Task.sleep(for: .milliseconds(100))
        try require(model.translationJob?.text == "Hello world", "Toolbar translation must recognize an image with no text first")
        var closed = false
        model.hideEditor = { closed = true }
        model.closeEditor()
        try require(closed && !model.isBusy && model.translationJob == nil, "Closing must dismiss the editor and cancel work")
        model.zoomFactor = 4
        model.acceptImage(sample(), title: "Next")
        model.acceptDraft()
        try require(model.zoomFactor == 1, "New images must start fitted to the viewport")
        let text = Mark(tool: .text, points: [UnitPoint(x: 0.1, y: 0.1)], colorHex: "111111", text: "Hello")
        model.addMark(text)
        model.undo()
        try require(model.marks.isEmpty, "Text must participate in annotation undo")
        var selectedFormat: RecordingFormat?
        model.beginRecording = { format, _ in selectedFormat = format }
        model.record(.gif)
        try require(selectedFormat == .gif, "GIF toolbar selection must reach the recording controller")
        model.recordingReady = true
        model.record(.video)
        try require(selectedFormat == .video, "Unsaved drafts must not redirect the new recording action")
        var scrollMode: ScrollCaptureMode?
        model.beginScrollCapture = { mode, _ in scrollMode = mode }
        model.captureScrolling(.manual)
        try require(scrollMode == .manual, "Manual long screenshot must reach its controller")
    }

    static func defaultPreferences() async throws {
        let suite = "Shiguang.DefaultPreferencesChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }

        defaults.set(TranslationProvider.ai.rawValue, forKey: "translationProvider")
        let first = AppModel(historyDirectory: folder, preferences: defaults)
        try require(first.translationProvider == .apple,
                    "A first run upgraded from an older version must default to Apple translation")
        try require(first.showsMenuBarIcon && first.menuBarIconStyle == .system,
                    "Menu bar visibility and monochrome icon must use safe defaults")

        first.translationProvider = .ai
        first.showsMenuBarIcon = false
        first.menuBarIconStyle = .lake
        let second = AppModel(historyDirectory: folder, preferences: defaults)
        try require(second.translationProvider == .ai,
                    "A translation engine explicitly selected after migration must persist")
        try require(!second.showsMenuBarIcon && second.menuBarIconStyle == .lake,
                    "Menu bar visibility and icon colour must persist across launches")

        defaults.set("cat", forKey: "menuBarDogStyle")
        let third = AppModel(historyDirectory: folder, preferences: defaults)
        try require(third.menuBarIconStyle == .system,
                    "A removed animal icon must fall back to the system icon")

        let customIconData = Data([0x89, 0x50, 0x4E, 0x47])
        third.customMenuBarIconData = customIconData
        third.menuBarIconStyle = .custom
        let fourth = AppModel(historyDirectory: folder, preferences: defaults)
        try require(fourth.menuBarIconStyle == .custom &&
                    fourth.customMenuBarIconData == customIconData,
                    "Custom menu bar image data must persist across launches")
    }

    static func manualHotkeyInput() async throws {
        let compact = try requireValue(HotkeySettings.parseInput("⌥⇧K"),
                                       "Compact modifier notation must be accepted")
        try require(compact.key == "K" && compact.option && compact.shift &&
                    !compact.control && !compact.command,
                    "⌥⇧K must parse into the expected modifier flags")

        let words = try requireValue(HotkeySettings.parseInput("control + option + s"),
                                     "Word modifier notation must be accepted")
        try require(words.key == "S" && words.control && words.option &&
                    !words.shift && !words.command,
                    "Word modifier notation must parse consistently")

        let optionLetter = try requireValue(HotkeySettings.fromKeyEvent(keyCode: 1, modifiers: [.option]),
                                            "Option+S must be captured from its physical key code")
        try require(optionLetter.key == "S" && optionLetter.option && !optionLetter.shift &&
                    optionLetter.keyCode == 1,
                    "Option+S capture must not depend on the modified text character")

        let optionDigit = try requireValue(HotkeySettings.fromKeyEvent(keyCode: 18, modifiers: [.option]),
                                           "Option+1 must be accepted")
        try require(optionDigit.key == "1" && optionDigit.option && optionDigit.keyCode == 18,
                    "Number keys must retain their physical key code")

        let optionFunction = try requireValue(
            HotkeySettings.fromKeyEvent(keyCode: 122, modifiers: [.option, .shift]),
            "Option+Shift+F1 must be accepted"
        )
        try require(optionFunction.key == "F1" && optionFunction.option && optionFunction.shift &&
                    optionFunction.keyCode == 122,
                    "Function keys must retain their physical key code")

        try require(HotkeySettings.fromKeyEvent(keyCode: 1, modifiers: []) == nil,
                    "A physical key without modifiers must be rejected")
        try require(HotkeySettings.parseInput("K") == nil,
                    "A shortcut without a modifier must be rejected")
        try require(HotkeySettings.parseInput("⌥⇧KK") == nil,
                    "A shortcut must contain exactly one letter key")
    }

    static func ocrCopyClosesAfterSuccess() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(historyDirectory: folder)
        var events: [String] = []
        model.hideEditor = { events.append("close") }
        model.sourceText = "识别结果"
        model.publishText = { _ in throw LocalError.storage("fixture") }
        model.copyText(model.sourceText, closeAfterCopy: true)
        try require(events.isEmpty && model.errorMessage != nil && model.sourceText == "识别结果",
                    "A failed OCR copy must preserve the open result for retry")
        model.publishText = { events.append($0) }
        model.copyText("", closeAfterCopy: true)
        model.copyText(model.sourceText, closeAfterCopy: true)
        try require(events == ["识别结果", "close"], "Only close after writing a nonempty OCR result")
    }

    static func selectedTextTranslation() async throws {
        try require(SelectedTextReader.selectedSubstring("🟢选中词 / rest", range: .init(location: 2, length: 3)) == "选中词" &&
                    SelectedTextReader.selectedSubstring("word", range: .init(location: 1, length: .max)) == nil,
                    "Range-only controls must extract exactly the selected UTF-16 text and reject stale ranges")
        try require(SelectedTextReader.normalized(nil) == nil,
                    "Missing selected text must not start translation")
        try require(SelectedTextReader.normalized(" \n\t ") == nil,
                    "Whitespace-only selected text must be rejected")
        try require(SelectedTextReader.normalized("  一段选中的文字。\n") == "一段选中的文字。",
                    "Selected text must be trimmed without changing its content")

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShiguangSelection-\(UUID().uuidString)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "Shiguang.Selection.\(UUID().uuidString)")!
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        model.translationProvider = .apple
        model.translateSelectedText("A selected sentence for translation.")
        try require(model.editorMode == .text,
                    "Selected text must open the standalone translation workspace")
        try require(model.sourceText == "A selected sentence for translation.",
                    "Selected text must be placed in the source editor")
        try require(model.translationJob != nil,
                    "Selected text must begin translation immediately")
        model.cancelTranslation()
    }

    static func aiTranslationRequests() async throws {
        try require(AITranslationService.endpoint(for: "https://api.example.com/v1")?.absoluteString ==
                    "https://api.example.com/v1/chat/completions",
                    "AI endpoint must append Chat Completions to a base URL")
        try require(AITranslationService.endpoint(for: "https://api.example.com/v1/chat/completions")?.absoluteString ==
                    "https://api.example.com/v1/chat/completions",
                    "A complete Chat Completions endpoint must remain unchanged")
        try require(AITranslationService.endpoint(for: "http://insecure.example.com") == nil,
                    "AI translation must require HTTPS")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAIURLProtocol.self]
        let session = URLSession(configuration: configuration)
        var capturedPath = ""
        var capturedAuthorization = ""
        var capturedBody = ""
        MockAIURLProtocol.handler = { request in
            capturedPath = request.url?.path ?? ""
            capturedAuthorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
            if let body = request.httpBody {
                capturedBody = String(data: body, encoding: .utf8) ?? ""
            }
            let data = Data(#"{"choices":[{"message":{"role":"assistant","content":"你好"}}]}"#.utf8)
            return (200, data)
        }
        defer { MockAIURLProtocol.handler = nil }
        let translated = try await AITranslationService(session: session).translate(
            text: "Hello",
            source: "en",
            target: "zh-Hans",
            configuration: AITranslationConfiguration(baseURL: "https://api.example.com/v1",
                                                       model: "test-model", instructions: "Keep names unchanged"),
            apiKey: "test-key"
        )
        try require(translated == "你好", "AI translation must decode assistant content")
        try require(capturedPath == "/v1/chat/completions", "AI request must use the configured endpoint")
        try require(capturedAuthorization == "Bearer test-key", "AI request must carry the API key as a bearer token")
        if !capturedBody.isEmpty {
            try require(capturedBody.contains("test-model") && capturedBody.contains("Hello") &&
                        capturedBody.contains("Keep names unchanged"),
                        "AI request body must include model, source text and custom instructions")
        }
    }

    static func localAISettings() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let magpie = home.appendingPathComponent(".config/magpie")
        let claude = home.appendingPathComponent(".claude")
        try fm.createDirectory(at: magpie, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: claude, withIntermediateDirectories: true)
        let gateway = magpie.appendingPathComponent("gateway.json")
        try Data(#"{"addr":"127.0.0.1:8765"}"#.utf8).write(to: gateway)
        try Data(#"{"claude":{"fields":{"model":"provider/sample"}}}"#.utf8)
            .write(to: magpie.appendingPathComponent("applied.json"))
        let local = try LocalAISource.magpie.load(home: home, environment: [:])
        try require(local.api == .openAIChat && local.key.isEmpty && local.model == "provider/sample" &&
                    local.baseURL == "http://127.0.0.1:8765/v1", "Read Magpie's gateway and selected model")
        let suite = "LocalAISettings." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = home.appendingPathComponent("history")
        let model = AppModel(historyDirectory: history, preferences: defaults)
        model.applyLocalAIConfiguration(local, from: .magpie)
        try require(model.localAISource == .magpie && model.aiReady && model.aiAPIKey.isEmpty,
                    "Magpie must be ready without a placeholder key")
        model.aiModel = "another-listed-model"
        let restarted = AppModel(historyDirectory: history, preferences: defaults)
        restarted.loadStoredAIAPIKey()
        try require(restarted.localAISource == .magpie && restarted.aiAPIKey.isEmpty,
                    "Changing models or reopening settings must preserve the source")
        restarted.aiBaseURL = "https://manual.invalid/v1"
        try require(restarted.localAISource == nil && !restarted.aiReady,
                    "Changing the endpoint restores manual credential entry")
        try Data(#"{"addr":"elsewhere.invalid:8765"}"#.utf8).write(to: gateway)
        do {
            _ = try LocalAISource.magpie.load(home: home, environment: [:])
            try require(false, "Magpie must be a local gateway")
        } catch LocalAISource.ReadError.address {}

        let file = claude.appendingPathComponent("settings.json")
        try Data(#"{"env":{"ANTHROPIC_API_KEY":"sample-key"},"model":"sample-model"}"#.utf8).write(to: file)
        let direct = try LocalAISource.claudeCode.load(home: home, environment: [:])
        try require(direct.api == .anthropicMessages && direct.key == "sample-key" &&
                    direct.baseURL == AITranslationAPI.anthropicMessages.defaultBaseURL,
                    "Use native authentication for an explicit API key")
        try Data(#"{"apiKeyHelper":"fake-helper"}"#.utf8).write(to: file)
        do {
            _ = try LocalAISource.claudeCode.load(home: home, environment: [:])
            try require(false, "A helper-only configuration cannot supply an API key")
        } catch LocalAISource.ReadError.credentials {}

        try Data(#"""
        {"model":"lower-priority","env":{"ANTHROPIC_MODEL":"sonnet[1m]","ANTHROPIC_AUTH_TOKEN":"sample-token",
        "ANTHROPIC_BASE_URL":"https://relay.invalid/proxy/v1/messages",
        "ANTHROPIC_DEFAULT_SONNET_MODEL":"provider/sample[1m]"}}
        """#.utf8).write(to: file)
        let proxy = try LocalAISource.claudeCode.load(home: home, environment: [:])
        try require(proxy.api == .anthropicBearer && proxy.model == "provider/sample" &&
                    proxy.baseURL == "https://relay.invalid/proxy/v1", "Resolve model tiers and proxy paths")
        let config = AITranslationConfiguration(baseURL: proxy.baseURL, model: proxy.model, api: proxy.api)
        let options = URLSessionConfiguration.ephemeral
        options.protocolClasses = [MockAIURLProtocol.self]
        let service = AITranslationService(session: URLSession(configuration: options))
        MockAIURLProtocol.handler = { request in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer sample-token",
                  request.value(forHTTPHeaderField: "x-api-key") == nil,
                  request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01"
            else { return (401, Data()) }
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/proxy/v1/models"): return (200, Data(#"{"data":[{"id":"provider/sample"}]}"#.utf8))
            case ("POST", "/proxy/v1/messages"): return (200, Data(#"{"content":[{"text":"你好"}]}"#.utf8))
            default: return (404, Data())
            }
        }
        defer { MockAIURLProtocol.handler = nil }
        let models = try await service.fetchModels(configuration: config, apiKey: proxy.key)
        let translation = try await service.translate(text: "hello", source: "en", target: "zh-Hans",
                                                      configuration: config, apiKey: proxy.key)
        try require(models.first?.id == proxy.model && translation == "你好",
                    "Imported bearer credentials must work for model discovery and translation")
    }

    static func aiModelDiscovery() async throws {
        let openAI = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "model-b",
            instructions: "",
            api: .openAIChat
        )
        let responses = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1/responses",
            model: "model-b",
            instructions: "",
            api: .openAIResponses
        )
        let anthropic = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "claude-test",
            instructions: "",
            api: .anthropicMessages
        )
        let gemini = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1beta",
            model: "gemini-test",
            instructions: "",
            api: .gemini
        )

        try require(AITranslationService.modelsEndpoint(for: openAI)?.path == "/v1/models",
                    "OpenAI model discovery must use the models endpoint")
        try require(AITranslationService.modelsEndpoint(for: responses)?.path == "/v1/models",
                    "Responses model discovery must remove the operation suffix")
        try require(AITranslationService.modelsEndpoint(for: anthropic)?.path == "/v1/models",
                    "Claude model discovery must use the versioned models endpoint")
        try require(AITranslationService.modelsEndpoint(for: gemini)?.path == "/v1beta/models",
                    "Gemini model discovery must use the models collection endpoint")

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MockAIURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        var observedMethod = ""
        var observedPath = ""
        var observedAuthorization = ""
        var observedAnthropicKey = ""
        var observedAnthropicVersion = ""
        var observedGeminiKey = ""
        MockAIURLProtocol.handler = { request in
            observedMethod = request.httpMethod ?? ""
            observedPath = request.url?.path ?? ""
            observedAuthorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
            observedAnthropicKey = request.value(forHTTPHeaderField: "x-api-key") ?? ""
            observedAnthropicVersion = request.value(forHTTPHeaderField: "anthropic-version") ?? ""
            observedGeminiKey = request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""

            if !observedAnthropicKey.isEmpty {
                return (200, Data(#"{"data":[{"id":"claude-a","display_name":"Claude A"}]}"#.utf8))
            }
            if !observedGeminiKey.isEmpty || observedPath == "/v1beta/models" {
                return (200, Data(#"{"models":[{"name":"models/gemini-2.5-pro","displayName":"Gemini 2.5 Pro"}]}"#.utf8))
            }
            return (200, Data(#"{"data":[{"id":"model-b"},{"id":"model-a"}]}"#.utf8))
        }
        defer { MockAIURLProtocol.handler = nil }

        let service = AITranslationService(session: session)
        let openAIModels = try await service.fetchModels(configuration: openAI,
                                                          apiKey: "openai-key")
        try require(openAIModels.map(\.id) == ["model-a", "model-b"],
                    "OpenAI model lists must decode and sort model IDs")
        try require(observedMethod == "GET" && observedPath == "/v1/models" &&
                    observedAuthorization == "Bearer openai-key",
                    "OpenAI model discovery must use GET and bearer authentication")

        let anthropicModels = try await service.fetchModels(configuration: anthropic,
                                                             apiKey: "anthropic-key")
        try require(anthropicModels == [AIModelOption(id: "claude-a", title: "Claude A")],
                    "Claude model lists must decode display names")
        try require(observedAnthropicKey == "anthropic-key" &&
                    observedAnthropicVersion == "2023-06-01",
                    "Claude model discovery must send the native authentication headers")

        let geminiModels = try await service.fetchModels(configuration: gemini,
                                                          apiKey: "gemini-key")
        try require(geminiModels == [AIModelOption(id: "gemini-2.5-pro",
                                                   title: "Gemini 2.5 Pro")],
                    "Gemini model lists must normalize the models/ prefix")
        try require(observedGeminiKey == "gemini-key",
                    "Gemini model discovery must send the Google API key header")
    }

    static func aiProtocolAutoFallback() async throws {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MockAIURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        let service = AITranslationService(session: session)
        let responses = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "deepseek-chat",
            instructions: "",
            api: .openAIResponses
        )

        var paths: [String] = []
        MockAIURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            paths.append(path)
            if path == "/v1/responses" {
                return (404, Data(#"{"error":{"message":"Unknown endpoint"}}"#.utf8))
            }
            return (200, Data(#"{"choices":[{"message":{"content":"自动切换成功"}}]}"#.utf8))
        }
        defer { MockAIURLProtocol.handler = nil }

        let result = try await service.translateWithProtocolFallback(
            text: "Hello",
            source: "en",
            target: "zh-Hans",
            configuration: responses,
            apiKey: "test-key"
        )
        try require(result.text == "自动切换成功" &&
                    result.api == .openAIChat &&
                    result.usedFallback,
                    "An unsupported Responses endpoint must fall back to Chat Completions")
        try require(paths == ["/v1/responses", "/v1/chat/completions"],
                    "Protocol fallback must retry the alternate OpenAI endpoint exactly once")

        paths = []
        MockAIURLProtocol.handler = { request in
            paths.append(request.url?.path ?? "")
            return (401, Data(#"{"error":{"message":"Invalid API key"}}"#.utf8))
        }
        var failed = false
        do {
            _ = try await service.translateWithProtocolFallback(
                text: "Hello",
                source: "en",
                target: "zh-Hans",
                configuration: responses,
                apiKey: "bad-key"
            )
        } catch {
            failed = true
        }
        try require(failed && paths == ["/v1/responses"],
                    "Authentication failures must not trigger an unnecessary protocol retry")
    }

    static func aiTranslationErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAIURLProtocol.self]
        let session = URLSession(configuration: configuration)
        MockAIURLProtocol.handler = { _ in
            (401, Data(#"{"error":{"message":"Invalid API key"}}"#.utf8))
        }
        defer { MockAIURLProtocol.handler = nil }
        var failed = false
        do {
            _ = try await AITranslationService(session: session).translate(
                text: "Hello", source: "en", target: "zh-Hans",
                configuration: AITranslationConfiguration(baseURL: "https://api.example.com/v1",
                                                           model: "test-model", instructions: ""),
                apiKey: "bad-key"
            )
        } catch {
            failed = true
            try require(error.localizedDescription.contains("Invalid API key"),
                        "AI server errors must surface the service message")
        }
        try require(failed, "A 401 response must fail translation")
    }

    static func aiProtocolCompatibility() async throws {
        let chat = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "chat-model",
            instructions: "",
            api: .openAIChat
        )
        let responses = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "responses-model",
            instructions: "",
            api: .openAIResponses
        )
        let anthropic = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1",
            model: "claude-test",
            instructions: "",
            api: .anthropicMessages
        )
        let gemini = AITranslationConfiguration(
            baseURL: "https://api.example.com/v1beta",
            model: "gemini-test",
            instructions: "",
            api: .gemini
        )
        try require(AITranslationService.endpoint(for: chat)?.path == "/v1/chat/completions",
                    "OpenAI Chat must append its native endpoint")
        try require(AITranslationService.endpoint(for: responses)?.path == "/v1/responses",
                    "OpenAI Responses must append its native endpoint")
        try require(AITranslationService.endpoint(for: anthropic)?.path == "/v1/messages",
                    "Claude Messages must append its native endpoint")
        try require(AITranslationService.endpoint(for: gemini)?.absoluteString ==
                    "https://api.example.com/v1beta/models/gemini-test:generateContent",
                    "Gemini must place the model in the generateContent path")
        try require(AITranslationService.endpoint(for: AITranslationConfiguration(
            baseURL: "http://127.0.0.1:11434/v1", model: "local")) != nil,
                    "Loopback OpenAI-compatible services may use local HTTP")
        try require(AITranslationService.endpoint(for: AITranslationConfiguration(
            baseURL: "http://remote.example.com/v1", model: "remote")) == nil,
                    "Non-loopback endpoints must still require HTTPS")

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MockAIURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        defer { MockAIURLProtocol.handler = nil }

        var capturedPath = ""
        var capturedBody: [String: Any] = [:]
        var capturedHeaders: [String: String] = [:]
        MockAIURLProtocol.handler = { request in
            capturedPath = request.url?.path ?? ""
            capturedHeaders = [
                "authorization": request.value(forHTTPHeaderField: "Authorization") ?? "",
                "x-api-key": request.value(forHTTPHeaderField: "x-api-key") ?? "",
                "anthropic-version": request.value(forHTTPHeaderField: "anthropic-version") ?? "",
                "x-goog-api-key": request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
            ]
            let data = requestBodyData(request)
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                capturedBody = body
            }
            return (200, Data(#"{"choices":[{"message":{"content":"聊天译文"}}]}"#.utf8))
        }
        let chatResult = try await AITranslationService(session: session).translate(
            text: "Hello", source: "en", target: "zh-Hans",
            configuration: chat, apiKey: "chat-key"
        )
        try require(chatResult == "聊天译文" && capturedPath == "/v1/chat/completions" &&
                    capturedHeaders["authorization"] == "Bearer chat-key" &&
                    capturedBody["model"] as? String == "chat-model",
                    "OpenAI Chat request contract must remain compatible: result=\(chatResult) " +
                    "path=\(capturedPath) headers=\(capturedHeaders) body=\(capturedBody)")

        capturedPath = ""
        capturedBody = [:]
        capturedHeaders = [:]
        MockAIURLProtocol.handler = { request in
            capturedPath = request.url?.path ?? ""
            capturedHeaders = [
                "authorization": request.value(forHTTPHeaderField: "Authorization") ?? "",
                "x-api-key": request.value(forHTTPHeaderField: "x-api-key") ?? "",
                "anthropic-version": request.value(forHTTPHeaderField: "anthropic-version") ?? "",
                "x-goog-api-key": request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
            ]
            let data = requestBodyData(request)
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                capturedBody = body
            }
            return (200, Data(#"{"output":[{"content":[{"type":"output_text","text":"响应译文"}]}]}"#.utf8))
        }
        let responsesResult = try await AITranslationService(session: session).translate(
            text: "Hello", source: "en", target: "zh-Hans",
            configuration: responses, apiKey: "responses-key"
        )
        try require(responsesResult == "响应译文" && capturedPath == "/v1/responses" &&
                    capturedBody["input"] as? String == "Hello" &&
                    capturedBody["instructions"] is String,
                    "OpenAI Responses must send instructions and decode output content")

        capturedPath = ""
        capturedBody = [:]
        capturedHeaders = [:]
        MockAIURLProtocol.handler = { request in
            capturedPath = request.url?.path ?? ""
            capturedHeaders = [
                "authorization": request.value(forHTTPHeaderField: "Authorization") ?? "",
                "x-api-key": request.value(forHTTPHeaderField: "x-api-key") ?? "",
                "anthropic-version": request.value(forHTTPHeaderField: "anthropic-version") ?? "",
                "x-goog-api-key": request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
            ]
            let data = requestBodyData(request)
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                capturedBody = body
            }
            return (200, Data(#"{"content":[{"type":"text","text":"Claude 译文"}]}"#.utf8))
        }
        let anthropicResult = try await AITranslationService(session: session).translate(
            text: "Hello", source: "en", target: "zh-Hans",
            configuration: anthropic, apiKey: "anthropic-key"
        )
        try require(anthropicResult == "Claude 译文" && capturedPath == "/v1/messages" &&
                    capturedHeaders["x-api-key"] == "anthropic-key" &&
                    capturedHeaders["anthropic-version"] == "2023-06-01" &&
                    capturedBody["max_tokens"] as? Int == 4096,
                    "Claude Messages must use x-api-key and its versioned message body")

        capturedPath = ""
        capturedBody = [:]
        capturedHeaders = [:]
        MockAIURLProtocol.handler = { request in
            capturedPath = request.url?.path ?? ""
            capturedHeaders = [
                "authorization": request.value(forHTTPHeaderField: "Authorization") ?? "",
                "x-api-key": request.value(forHTTPHeaderField: "x-api-key") ?? "",
                "anthropic-version": request.value(forHTTPHeaderField: "anthropic-version") ?? "",
                "x-goog-api-key": request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
            ]
            let data = requestBodyData(request)
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                capturedBody = body
            }
            return (200, Data(#"{"candidates":[{"content":{"parts":[{"text":"Gemini 译文"}]}}]}"#.utf8))
        }
        let geminiResult = try await AITranslationService(session: session).translate(
            text: "Hello", source: "en", target: "zh-Hans",
            configuration: gemini, apiKey: "gemini-key"
        )
        try require(geminiResult == "Gemini 译文" &&
                    capturedPath == "/v1beta/models/gemini-test:generateContent" &&
                    capturedHeaders["x-goog-api-key"] == "gemini-key" &&
                    capturedBody["systemInstruction"] != nil &&
                    capturedBody["contents"] != nil,
                    "Gemini must use generateContent, google key header and native body")

        let local = AITranslationConfiguration(
            baseURL: "http://127.0.0.1:11434/v1",
            model: "local-model",
            instructions: "",
            api: .openAIChat
        )
        MockAIURLProtocol.handler = { _ in
            (200, Data(#"{"choices":[{"message":{"content":"本机译文"}}]}"#.utf8))
        }
        let localResult = try await AITranslationService(session: session).translate(
            text: "Hello", source: "en", target: "zh-Hans",
            configuration: local, apiKey: ""
        )
        try require(localResult == "本机译文",
                    "Loopback OpenAI-compatible services must work without an API key")
        try require(local.allowsEmptyAPIKey,
                    "Local configuration must explicitly allow an empty API key")
    }

    static func toolboxEncodingAndDecoding() async throws {
        let sample = "NookBox 你好 😀 /?&=+"
        for mode in EncodingMode.allCases {
            let encoded = try EncodingTool.convert(sample, mode: mode, decoding: false)
            let decoded = try EncodingTool.convert(encoded, mode: mode, decoding: true)
            try require(decoded == sample, "\(mode.title) round-trip must preserve text")
        }

        let unpadded = try EncodingTool.convert("SGVsbG8", mode: .base64, decoding: true)
        try require(unpadded == "Hello",
                    "Unpadded Base64 must decode cleanly")
        let jwtHeader = try EncodingTool.convert("eyJhbGciOiJIUzI1NiJ9", mode: .base64, decoding: true)
        try require(jwtHeader == "{\"alg\":\"HS256\"}",
                    "JWT-style Base64 must decode cleanly")
        let urlSafe = Data("你好?>".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let urlSafeDecoded = try EncodingTool.convert(urlSafe, mode: .base64, decoding: true)
        try require(urlSafeDecoded == "你好?>",
                    "URL-safe Base64 must decode cleanly")

        var rejectedInvalidBase64 = false
        do { _ = try EncodingTool.convert("!!!!", mode: .base64, decoding: true) }
        catch { rejectedInvalidBase64 = true }
        try require(rejectedInvalidBase64, "Invalid Base64 characters must throw an error")

        var rejectedBadUnicode = false
        do { _ = try EncodingTool.convert("\\uD83D\\", mode: .unicode, decoding: true) }
        catch { rejectedBadUnicode = true }
        try require(rejectedBadUnicode, "Truncated surrogate Unicode escape must throw instead of crashing")

        let unicodeDecoded = try EncodingTool.convert("\\u{1F600}\\u4f60", mode: .unicode, decoding: true)
        try require(unicodeDecoded == "😀你",
                    "Braced and 4-digit Unicode escapes must both decode")
        let hexDecoded = try EncodingTool.convert("0x48 0x65 0x6c 0x6c 0x6f", mode: .hex, decoding: true)
        try require(hexDecoded == "Hello",
                    "0x-prefixed hex tokens must decode")
        let urlDecoded = try EncodingTool.convert("%E4%BD%A0%E5%A5%BD%20NookBox", mode: .url, decoding: true)
        try require(urlDecoded == "你好 NookBox",
                    "URL percent encoding must decode")
    }

    static func launcherCodecCommands() throws {
        let base64 = LauncherCodecRequest("B64 5L2g5aW9")?.preview()
        let decoded = try base64?.decoded.get()
        try require(decoded == "你好", "A launcher Base64 command should offer the decoded UTF-8 text")
        let spaces = LauncherCodecRequest("base64  a ")?.preview()
        try require(spaces?.encoded == "IGEg", "Only the command separator may be removed")
        let url = LauncherCodecRequest("url a%20b")?.preview()
        let urlText = try url?.decoded.get()
        try require(urlText == "a b" && url?.encoded == "a%2520b", "Both URL conversion directions must be available")
        guard case .failure? = LauncherCodecRequest("b64 !!!!")?.preview().decoded else {
            throw FeatureFailure(message: "Invalid input must never produce a copyable decoded value")
        }
        try require(LauncherCodecRequest("url")?.input == "", "Bare commands should offer an input example")
        for search in ["base64.txt", "/tmp/url", "https://example.org", "xt 用户名称"] {
            try require(LauncherCodecRequest(search) == nil, "Other launcher searches must stay untouched")
        }
    }

    static func textToolboxGeneration() async throws {
        try require(VariableNameTransformer.convert(
            "user profile", defaultStyle: .lowerCamel).value == "userProfile",
                    "Lower camel conversion must produce xt-style names")
        try require(VariableNameTransformer.convert(
            "user profile", defaultStyle: .upperCamel).value == "UserProfile",
                    "Upper camel conversion must capitalize every word")
        try require(VariableNameTransformer.convert(
            "用户 名称", defaultStyle: .lowerCamel).value == "userName",
                    "Chinese phrases must translate into English before variable naming: " +
                    VariableNameTransformer.convert("用户 名称", defaultStyle: .lowerCamel).value)
        try require(VariableNameTransformer.convert(
            "lt 用户登录页面", defaultStyle: .upperCamel).value == "userLoginPage",
                    "lt must alias lower camel and translate Chinese arguments into English")
        try require(QuickLauncherParser.invocation(from: "xt 用户登录") ==
                    QuickLauncherInvocation(command: .variable(.lowerCamel), argument: "用户登录"),
                    "Launcher parser must split command aliases and Chinese arguments")
        try require(QuickLauncherParser.invocation(from: "lt用户登录")?.command == .variable(.lowerCamel),
                    "Launcher parser must accept a command immediately followed by Chinese")
        try require(QuickLauncherCommand.matching("sfz") == .random(.identityCard),
                    "Launcher commands must expose short Chinese aliases")
        try require(VariableNameTransformer.convert(
            "snake API response", defaultStyle: .lowerCamel).value == "api_response",
                    "Command prefixes must override the selected variable style")
        try require(VariableNameTransformer.convert(
            "upper API response", defaultStyle: .lowerCamel).value == "API_RESPONSE",
                    "Constant command must generate upper snake case")
        try require(RandomDataType.fromKeyword("地址") == .address,
                    "Quick input must recognize the address keyword")
        try require(RandomDataType.fromKeyword("  IP  ") == .ipv4,
                    "Quick input keyword matching must ignore whitespace and case")
        try require(RandomDataType.fromKeyword("身份证") == .identityCard,
                    "Quick input must recognize the identity card keyword")
        try require(RandomDataType.fromKeyword("random-email") == nil,
                    "Quick input keywords must be exact to avoid accidental random generation")

        for type in RandomDataType.allCases {
            let value = RandomDataGenerator.generate(type)
            try require(!value.isEmpty, "Random \(type.title) must not be empty")
            switch type {
            case .email:
                try require(value.contains("@") && value.contains("."),
                            "Generated email must contain a domain")
            case .address:
                try require(value.contains("号") && value.contains("室"),
                            "Generated address must be a complete sample address")
            case .phone:
                try require(value.count == 11 && value.allSatisfy(\.isNumber),
                            "Generated mobile number must contain 11 digits")
            case .ipv4:
                let parts = value.split(separator: ".").compactMap { Int($0) }
                try require(parts.count == 4 && parts.allSatisfy { (0...255).contains($0) },
                            "Generated IPv4 address must be valid")
            case .identityCard:
                try require(value.count == 18 && RandomDataGenerator.isChecksumValidIdentityCard(value),
                            "Generated identity card must have a valid checksum")
            case .uuid:
                try require(UUID(uuidString: value) != nil, "Generated UUID must be valid")
            case .password:
                try require(value.count == 16 &&
                            value.contains(where: \.isLowercase) &&
                            value.contains(where: \.isUppercase) &&
                            value.contains(where: \.isNumber) &&
                            value.contains { !$0.isLetter && !$0.isNumber },
                            "Generated password must include every character class")
            case .name:
                try require(value.count >= 2, "Generated name must contain at least two characters")
            }
        }
    }

    static func draftCancellationDismissesWindows() async throws {
        let suite = "Shiguang.DraftCancellationChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        defaults.set(false, forKey: "autoTranslate")
        defaults.set(true, forKey: "keepHistory")

        for mode: AppModel.EditorMode in [.annotation, .recognition, .text] {
            for useEscape in [false, true] {
                let model = AppModel(historyDirectory: folder, preferences: defaults)
                model.acceptImage(sample(), title: "Unconfirmed screenshot")
                model.editorMode = mode
                var editorVisible = true
                var overlayVisible = true
                var dismissedBeforeReset = true
                var reopenedWindows = 0
                model.hideEditor = { [unowned model] in
                    editorVisible = false
                    dismissedBeforeReset = dismissedBeforeReset && model.image != nil
                }
                model.closeCaptureOverlay = { [unowned model] in
                    overlayVisible = false
                    dismissedBeforeReset = dismissedBeforeReset && model.image != nil
                }
                model.showEditor = { reopenedWindows += 1 }
                model.showWorkspace = { reopenedWindows += 1 }

                if useEscape { model.closeEditor() }
                else { model.discardDraft() }

                try require(!editorVisible && !overlayVisible,
                            "Cancel and Esc must dismiss both editor windows, including text mode")
                try require(dismissedBeforeReset,
                            "Dismiss windows before clearing the screenshot so translation UI cannot flash")
                try require(reopenedWindows == 0 && model.editorMode == .annotation,
                            "Cancel must not open another workspace or switch to text translation")
                try require(model.image == nil && model.draftImage == nil && model.sourceText.isEmpty &&
                            model.translatedText.isEmpty && model.translationJob == nil && !model.isBusy,
                            "Cancel must clear the entire draft")
                let saved = try model.store!.load()
                try require(model.records.isEmpty && saved.isEmpty,
                            "A canceled screenshot must not be saved to history")
            }
        }
    }

    static func textTranslationRequiresExplicitEntry() async throws {
        let suite = "Shiguang.TextEntryChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        defaults.set(false, forKey: "autoTranslate")
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        try require(model.image == nil && model.editorMode == .annotation,
                    "An empty model must not implicitly select text translation")
        var opened = 0
        model.showEditor = { opened += 1 }
        model.newText()
        try require(opened == 1 && model.image == nil && model.editorMode == .text,
                    "New text must explicitly open text translation")
        model.acceptImage(sample(), title: "Screenshot")
        try require(model.editorMode == .annotation, "A new screenshot must return to image editing")
        model.startTextTranslation()
        try require(model.image == nil && model.draftImage == nil && model.editorMode == .text,
                    "The translation menu must open text mode without retaining a screenshot draft")
    }

    static func recordingDimensions() async throws {
        let size = RecordingExport.videoSize(CGSize(width: 5119, height: 2879))
        try require(size.width <= 2560 && Int(size.width) % 2 == 0 && Int(size.height) % 2 == 0,
                    "H.264 output must use bounded, even pixel dimensions")
        let small = RecordingExport.videoSize(CGSize(width: 3, height: 5))
        try require(small.width == 2 && small.height == 4, "Small valid regions must remain encodable")
    }

    static func recordingDraftRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mp4")
        let bytes = Data("recording fixture".utf8)
        try bytes.write(to: source)
        let store = RecordingDraftStore(directory: folder.appendingPathComponent("Pending"))
        let saved = try store.preserve(source, format: .gif)
        let second = try store.preserve(source, format: .gif)
        let third = try store.preserve(source, format: .video)
        try require(Set(store.loadAll().map { $0.url.resolvingSymlinksInPath() }) == Set([saved, second, third].map { $0.resolvingSymlinksInPath() }),
                    "New MP4 and GIF recordings must preserve every unsaved draft")
        try FileManager.default.removeItem(at: source)
        let reopened = RecordingDraftStore(directory: store.directory)
        let drafts = reopened.loadAll()
        try require(!drafts.isEmpty && drafts.contains(where: { $0.url.resolvingSymlinksInPath() == saved.resolvingSymlinksInPath() && $0.format == .gif }),
                    "Cancelled saves must remain available after relaunch")
        let recoveredBytes = try Data(contentsOf: saved)
        try require(recoveredBytes == bytes, "Recovered recording must retain its contents")
        try store.removeExported(saved)
        try require(Set(store.loadAll().map { $0.url.resolvingSymlinksInPath() }) == Set([second, third].map { $0.resolvingSymlinksInPath() }), "Successful export must clear only its own pending draft")
    }

    static func draftCommitIsTransactional() async throws {
        let suite = "Shiguang.ConfirmationChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        defaults.set(true, forKey: "keepHistory")
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        var copied = 0
        var pinned = 0
        var copiedImage: NSImage?
        var pinnedImage: NSImage?
        var pinnedRect: CGRect?
        var pinSawActiveDraft = false
        model.publishImage = { copied += 1; copiedImage = $0 }
        model.pinImage = { image, rect in
            pinned += 1
            pinnedImage = image
            pinnedRect = rect
            pinSawActiveDraft = model.draftImage != nil
        }
        model.acceptImage(sample(), title: "Existing")
        model.sourceText = "Original history"
        model.confirmDraft()
        let original = try model.store!.load()
        model.acceptImage(sample(), title: "Draft")
        model.sourceEdited("Unconfirmed text")
        let mark = Mark(tool: .text, points: [UnitPoint(x: 0.1, y: 0.1)], colorHex: "111111", text: "Draft mark")
        model.addMark(mark)
        let unchanged = try model.store!.load()
        try require(unchanged.count == 1 && unchanged.first?.text == "Original history",
                    "Draft recognition and marks must not mutate the previously selected history record")
        model.exportImage()
        model.requestPin()
        try require(copied == 1 && pinned == 1 && model.draftImage == nil && !pinSawActiveDraft && pinnedRect == nil &&
                    pinnedImage?.pngData == ImageRenderer.render(sample(), marks: [mark]).pngData,
                    "Pin must dismiss the draft first, then immediately publish the annotated image without copying it")
        let pinnedHistory = try model.store!.load()
        try require(pinnedHistory.count == original.count &&
                    pinnedHistory.first?.text == original.first?.text,
                    "Pinning directly must not add or overwrite a PNG/history record")
        model.acceptImage(sample(), title: "Cancelled")
        model.discardDraft()
        try require(copied == 1 && pinned == 1,
                    "Cancel must not copy or pin a discarded draft")
        let cancelled = try model.store!.load()
        try require(cancelled.count == original.count && cancelled.first?.text == original.first?.text,
                    "Cancel must not add or overwrite a PNG/history record")
        model.acceptImage(sample(), title: "Confirmed")
        model.sourceText = "Confirmed text"
        model.translatedText = "Confirmed translation"
        model.addMark(mark)
        var closed = false
        model.closeCaptureOverlay = { closed = true }
        model.confirmDraft()
        let saved = try model.store!.load()
        try require(closed && model.draftImage == nil && saved.count == 2 &&
                    saved.first?.text == "Confirmed text" && saved.first?.translation == "Confirmed translation" &&
                    saved.first?.marks == [mark], "Confirmation must commit all draft content once, then close the editor")
        try require(copied == 2 && pinned == 1 &&
                    copiedImage?.pngData == ImageRenderer.render(sample(), marks: [mark]).pngData,
                    "Checkmark must copy the fully annotated image by default")
        model.requestPin()
        try require(pinned == 2 && pinnedRect == nil,
                    "Pin must be available immediately for an already confirmed image")
        model.confirmDraft()
        try require(model.records.count == 2 && copied == 2, "Repeated confirmation must not duplicate history or clipboard writes")
        model.keepHistory = false
        model.acceptImage(sample(), title: "Clipboard only")
        model.confirmDraft()
        try require(copied == 3 && model.draftImage == nil && model.records.count == 2,
                    "History disabled must still copy immediately without a save dialog")
        let region = CGRect(x: 100, y: 150, width: 300, height: 200)
        model.acceptImage(sample(), title: "Pinned region", inlineRect: region)
        model.requestPin()
        try require(pinned == 3 && pinnedRect == region && model.draftImage == nil && copied == 3,
                    "Pinning a screen selection must place the pin over the captured area without copying it")
        var recordingRegion: CGRect?
        model.beginRecording = { _, selected in recordingRegion = selected }
        model.acceptImage(sample(), title: "Selected region", inlineRect: region)
        model.record(.gif)
        try require(recordingRegion == region && model.draftImage == nil && copied == 3,
                    "Recording must reuse the edited selection without saving the image or selecting again")
        var scrollingRegion: CGRect?
        model.beginScrollCapture = { _, selected in scrollingRegion = selected }
        model.acceptImage(sample(), title: "Scrolling region", inlineRect: region)
        model.captureScrolling(.manual)
        try require(scrollingRegion == region && copied == 3, "Long capture must receive the existing selection")
    }

    static func recordingConfirmation() async throws {
        for format in RecordingFormat.allCases {
            let session = RecordingSession(format: format)
            try require(!session.requestConfirmation() && session.begin(), "Selecting a region alone cannot save a recording")
            session.didStart()
            try require(session.stop() && !session.confirmRequested, "Stopping must enter preview without confirmation")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("draft.mp4")
            session.didFinish(url)
            try require(session.phase == .review && session.movieURL == url && !session.confirmRequested,
                        "A finished MP4/GIF must remain an unconfirmed draft")
            session.cancel()
            session.didFinish(url)
            try require(session.cancelled && session.movieURL == nil && !session.requestConfirmation(),
                        "Cancel must invalidate late finish callbacks and prevent persistence")
            let confirmed = RecordingSession(format: format)
            _ = confirmed.begin()
            confirmed.didStart()
            try require(confirmed.requestConfirmation() && confirmed.stop(), "Checkmark while recording must request save then stop")
            confirmed.didFinish(url)
            try require(confirmed.beginCopy() && !confirmed.requestConfirmation(), "Copying must be a single confirmed transaction")
            confirmed.didCommit()
            try require(confirmed.phase == .confirmed, "Only a confirmed finished movie can be committed")
            let paused = RecordingSession(format: format)
            _ = paused.begin(); paused.didStart()
            try require(paused.pause() && !paused.requestConfirmation(), "Wait for a pause to finalize before confirmation")
            paused.didPause()
            try require(paused.phase == .paused && paused.resume(), "A paused recording must resume the same draft")
            paused.didStart()
            _ = paused.pause(); paused.didPause()
            try require(paused.requestConfirmation() && paused.stop(), "Confirming while paused must finalize and copy")
            paused.didFinish(url)
            try require(paused.beginCopy(), "A paused recording must use the same confirmation transaction")
            paused.cancel(); paused.didPause(); paused.didFinish(url)
            try require(paused.cancelled && paused.movieURL == nil && !paused.resume(), "Late pause callbacks must not revive cancellation")
        }
    }

    static func screenSelectionGeometry() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let secondary = CGRect(x: -800, y: -100, width: 800, height: 600)
        let window = CaptureSelectionGeometry.windowRect(CGRect(x: -750, y: 350, width: 400, height: 300),
            primaryTop: 700, screenFrame: secondary)
        try require(window == CGRect(x: 50, y: 150, width: 400, height: 300),
                    "Window snapping must convert global CG coordinates on offset displays")
        let initial = CGRect(x: 100, y: 150, width: 300, height: 200)
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.midX, y: initial.maxY + 6),
                in: initial
            ) == .top,
            "Any point along the top edge must start a resize"
        )
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.minX + 4, y: initial.minY + 5),
                in: initial
            ) == .bottomLeft,
            "The inside corner band must also be draggable"
        )
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.maxX - 5, y: initial.midY),
                in: initial
            ) == .right,
            "Any point along the right edge must start a resize"
        )
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.midX, y: initial.minY + 3),
                in: initial
            ) == .bottom,
            "Any point along the bottom edge must start a resize"
        )
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.maxX - 3, y: initial.maxY - 4),
                in: initial
            ) == .topRight,
            "Every selection corner must start a two-axis resize"
        )
        try require(
            CaptureSelectionGeometry.handle(
                at: CGPoint(x: initial.midX, y: initial.midY),
                in: initial
            ) == nil,
            "The selection centre must remain available for moving or annotating"
        )
        let resized = CaptureSelectionGeometry.resized(initial, handle: .topLeft,
            delta: CGSize(width: -40, height: 50), bounds: bounds)
        try require(resized == CGRect(x: 60, y: 150, width: 340, height: 250), "Resize must retain the opposite corner in screen coordinates")
        let crossed = CaptureSelectionGeometry.resized(initial, handle: .left,
            delta: CGSize(width: 1000, height: 0), bounds: bounds)
        try require(crossed.width == 8 && crossed.maxX == initial.maxX, "Crossing a handle must keep a valid crop")
        let moved = CaptureSelectionGeometry.clamped(initial.offsetBy(dx: 1000, dy: -1000), to: bounds)
        try require(bounds.contains(moved) && moved.size == initial.size, "Moving must preserve size and remain on the original display")
        let barSize = CGSize(width: 600, height: 46)
        let below = CaptureSelectionGeometry.toolbarFrame(selection: initial, size: barSize, visible: bounds)
        try require(abs(below.maxY - (initial.minY - 10)) < 0.01 && bounds.contains(below),
                    "Toolbar must default to a 10pt gap below the selection")
        let low = CGRect(x: 800, y: 0, width: 100, height: 80)
        let above = CaptureSelectionGeometry.toolbarFrame(selection: low, size: barSize, visible: bounds)
        try require(above.minY == low.maxY + 10 && bounds.contains(above),
                    "A bottom-edge crop must attach above with the same 10pt gap")
        let tall = CGRect(x: 280, y: 0, width: 180, height: 700)
        let side = CaptureSelectionGeometry.toolbarFrame(
            selection: tall, size: CGSize(width: 220, height: 46), visible: bounds)
        try require(side.minX == tall.maxX + 10 && bounds.contains(side),
                    "A full-height selection must attach to the nearest horizontal edge")

        let pinned = PinnedWindowGeometry.resizedContentSize(
            current: CGSize(width: 400, height: 200), imageAspectRatio: 0.5,
            scale: 1.25, chromeHeight: 28, visibleFrameSize: CGSize(width: 1000, height: 700))
        try require(pinned == CGSize(width: 500, height: 250),
                    "Pinned image zoom must scale both dimensions proportionally")
        let pinnedMaximum = PinnedWindowGeometry.resizedContentSize(
            current: pinned, imageAspectRatio: 0.5, scale: 10,
            chromeHeight: 28, visibleFrameSize: CGSize(width: 1000, height: 700))
        try require(pinnedMaximum.width * 0.5 + 28 <= 700 * 0.92 &&
                    pinnedMaximum.width <= 1000 * 0.92,
                    "Pinned image zoom must remain inside the visible screen")
        let pinnedFrame = PinnedWindowGeometry.anchoredFrame(
            currentFrame: CGRect(x: 300, y: 250, width: 400, height: 228),
            currentContentSize: CGSize(width: 400, height: 200),
            targetContentSize: CGSize(width: 500, height: 250),
            anchorInContent: CGPoint(x: 100, y: 50), chromeHeight: 28, visibleFrame: bounds)
        try require(abs(pinnedFrame.minX - 275) < 0.01 && abs(pinnedFrame.minY - 237.5) < 0.01 &&
                    bounds.contains(pinnedFrame),
                    "Pinned image zoom must keep the point under the pointer stable")
    }

    static func retinaCropAndMarkAnchors() async throws {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let red = NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)
        let blue = NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1)
        for y in 0..<4 { for x in 0..<8 { bitmap.setColor(y < 2 ? red : blue, atX: x, y: y) } }
        let image = NSImage(cgImage: bitmap.cgImage!, size: CGSize(width: 4, height: 2))
        let crop = CaptureSelectionGeometry.crop(image, rect: CGRect(x: 0, y: 0, width: 2, height: 1), displaySize: image.size)!
        let pixels = NSBitmapImageRep(data: crop.pngData!)!
        try require(pixels.pixelsWide == 4 && pixels.pixelsHigh == 2, "Retina cropping must retain source pixel density")
        try require(pixels.colorAt(x: 0, y: 0)!.usingColorSpace(.deviceRGB)!.blueComponent > 0.9,
                    "AppKit bottom-left selections must crop the correct CG image rows")
        let old = CGRect(x: 10, y: 20, width: 100, height: 80), next = CGRect(x: 30, y: 30, width: 50, height: 40)
        let mark = Mark(tool: .text, points: [UnitPoint(x: 0.1, y: 0.2)], colorHex: "111111", text: "Anchor", fontSize: 0.1)
        let mapped = CaptureSelectionGeometry.remap(mark, from: old, to: next)
        let p = mapped.points[0]
        try require(abs(next.minX + p.x * next.width - (old.minX + 10)) < 0.001 &&
                    abs(next.maxY - p.y * next.height - (old.maxY - 16)) < 0.001,
                    "Changing crop bounds must preserve annotation screen anchors, including clipped marks")
        try require(p.x < 0 && mapped.fontSize == 0.2, "Clipped marks must remain recoverable and retain their absolute font size")
    }

    static func adjustedSelectionStaysDraft() async throws {
        let suite = "Shiguang.SelectionChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        model.acceptImage(sample(), title: "Selected screen", inlineRect: CGRect(x: 0, y: 0, width: 200, height: 100))
        let mark = Mark(tool: .rectangle, points: [UnitPoint(x: 0.3, y: 0.3), UnitPoint(x: 0.7, y: 0.7)], colorHex: "E45F3C")
        model.addMark(mark)
        let adjusted = CGRect(x: 25, y: 20, width: 100, height: 60)
        model.updateCaptureRegion(sample(), rect: adjusted) { CaptureSelectionGeometry.remap($0,
            from: CGRect(x: 0, y: 0, width: 200, height: 100), to: adjusted) }
        try require(model.captureRect == adjusted && model.draftImage != nil && model.records.isEmpty,
                    "Moving and resizing must not confirm or write screenshot history")
        var usedRegion: CGRect?
        model.beginRecording = { _, rect in usedRegion = rect }
        model.record(.video)
        try require(usedRegion == adjusted && model.draftImage == nil && model.records.isEmpty,
                    "Recording must inherit the adjusted screen region without committing the screenshot")
    }

    static func textWindowsAndLanguageDefaults() async throws {
        let suite = "Shiguang.TextWindowChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        let model = AppModel(historyDirectory: folder, preferences: defaults, recognizeImage: { _ in "Hello world" })
        var overlays = 0, editors = 0
        model.showCaptureOverlay = { _, _ in overlays += 1 }
        model.showEditor = { editors += 1 }
        model.acceptImage(sample(), title: "Translate", translate: true,
                          inlineRect: CGRect(x: 0, y: 0, width: 200, height: 100))
        try require(overlays == 0 && editors == 1 && model.editorMode == .text,
                    "Capture-and-translate must never display an image editor, including during OCR")
        try await Task.sleep(for: .milliseconds(50))
        try require(model.translationJob?.target == "zh-Hans", "English source must default to Chinese")
        model.cancelTranslation()
        model.sourceText = "这是用于测试语言自动识别的一段中文。"
        model.sourceLanguage = "auto"
        model.requestTranslation()
        try require(model.translationJob?.target == "en", "Chinese source must default to English")
        model.cancelTranslation()
        model.languageEdited(target: "ja")
        model.requestTranslation()
        try require(model.translationJob?.target == "ja", "An explicit target choice must be respected after detection")
        model.cancelTranslation()
        model.discardDraft()
        model.acceptImage(sample(), title: "OCR")
        model.recognizeInWindow()
        try require(model.editorMode == .recognition, "OCR must use the dedicated recognition window")
        model.closeEditor()
    }

    static func annotationToolkitAndLanguageSwap() async throws {
        let suite = "Shiguang.AnnotationToolkitChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        let model = AppModel(historyDirectory: folder, preferences: defaults)
        model.acceptImage(sample(), title: "Toolkit")
        let ellipse = Mark(tool: .ellipse, points: [UnitPoint(x: 0.1, y: 0.1), UnitPoint(x: 0.4, y: 0.5)],
                           colorHex: "E45F3C", filled: true)
        let line = Mark(tool: .line, points: [UnitPoint(x: 0.6, y: 0.2), UnitPoint(x: 0.9, y: 0.2)],
                        colorHex: "347A64")
        let highlighter = Mark(tool: .highlighter,
                               points: [UnitPoint(x: 0.6, y: 0.6), UnitPoint(x: 0.9, y: 0.6)],
                               colorHex: "3975B7")
        let number = Mark(tool: .number, points: [UnitPoint(x: 0.5, y: 0.8)],
                          colorHex: "1C2723", filled: nil, text: "1", fontSize: nil)
        for mark in [ellipse, line, highlighter, number] { model.addMark(mark) }
        try require(model.marks.count == 4 && model.canUndo, "New annotation tools must enter the undo stack")
        func coloredPixelCount(_ mark: Mark, where predicate: (NSColor) -> Bool) -> Int {
            let bitmap = NSBitmapImageRep(data: ImageRenderer.render(sample(), marks: [mark]).pngData!)!
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), predicate(color) {
                        count += 1
                    }
                }
            }
            return count
        }
        let ellipsePixels = coloredPixelCount(ellipse) {
            $0.redComponent > 0.7 && $0.greenComponent < 0.6
        }
        let linePixels = coloredPixelCount(line) {
            $0.greenComponent > $0.redComponent + 0.1
        }
        let highlighterPixels = coloredPixelCount(highlighter) {
            $0.blueComponent > $0.redComponent + 0.1 && $0.greenComponent > 0.7
        }
        let numberPixels = coloredPixelCount(number) {
            $0.redComponent < 0.3 && $0.greenComponent < 0.3 && $0.blueComponent < 0.3
        }
        try require(ellipsePixels > 500, "Ellipse fill must paint the selected interior")
        try require(linePixels > 20 && highlighterPixels > 100 && numberPixels > 100,
                    "Line, highlighter and numbered marker must render onto the image " +
                    "(line=\(linePixels), highlighter=\(highlighterPixels), number=\(numberPixels))")
        model.undo()
        try require(model.marks.count == 3 && model.canRedo, "Undo must be reversible")
        model.redo()
        try require(model.marks.count == 4 && !model.canRedo, "Redo must restore the annotation")
        model.discardDraft()
        model.newText()
        model.sourceText = "Hello"
        model.sourceLanguage = "en"
        model.targetLanguage = "zh-Hans"
        model.swapTranslationLanguages()
        try require(model.sourceLanguage == "zh-Hans" && model.targetLanguage == "en" && model.translatedText.isEmpty,
                    "Language swap must reverse the current pair and clear stale translation")
        model.closeEditor()
        model.translateClipboardContent(image: nil, text: "A clipboard sentence for translation.")
        try require(model.editorMode == .text && model.sourceText == "A clipboard sentence for translation." &&
                    model.translationJob?.target == "zh-Hans",
                    "Clipboard translation failed: mode=\(model.editorMode) source=\(model.sourceText) " +
                    "target=\(model.translationJob?.target ?? "nil") busy=\(model.isBusy)")
        model.cancelTranslation()
    }

    static func movieAndGIF() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("test.mp4")
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48
        ])
        writer.add(input)
        try require(writer.startWriting(), "Start video encoder: \(writer.error?.localizedDescription ?? "")")
        writer.startSession(atSourceTime: .zero)
        let deadline = Date().addingTimeInterval(20)
        for frame in 0..<12 {
            while !input.isReadyForMoreMediaData {
                if Date() > deadline { throw FeatureFailure(message: "Video encoder timed out") }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32ARGB, nil, &buffer)
            guard let buffer else { throw FeatureFailure(message: "Could not allocate video frame") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let data = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<48 {
                for x in 0..<64 {
                    let p = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
                    data[p] = 255; data[p + 1] = UInt8(frame * 20); data[p + 2] = UInt8(x * 3); data[p + 3] = 40
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            try require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)), "Append video frame")
        }
        input.markAsFinished()
        await writer.finishWriting()
        try require(writer.status == .completed, "Video must finalize successfully")
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration)
        try require(duration.seconds > 1, "MP4 must have a playable duration")
        let gif = folder.appendingPathComponent("test.gif")
        try await RecordingExport.gif(from: movie, to: gif)
        guard let source = CGImageSourceCreateWithURL(gif as CFURL, nil) else { throw FeatureFailure(message: "GIF must be readable") }
        let count = CGImageSourceGetCount(source)
        try require(count >= 10, "GIF must contain animation frames")
        let first = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        let last = CGImageSourceCreateImageAtIndex(source, count - 1, nil)!
        try require(first.width == 64 && first.height == 48, "GIF must preserve capture aspect ratio")
        let firstColor = NSBitmapImageRep(cgImage: first).colorAt(x: 10, y: 10)!.usingColorSpace(.deviceRGB)!
        let lastColor = NSBitmapImageRep(cgImage: last).colorAt(x: 10, y: 10)!.usingColorSpace(.deviceRGB)!
        try require(abs(firstColor.redComponent - lastColor.redComponent) > 0.3, "GIF must animate changing video content")
        let joined = folder.appendingPathComponent("resumed.mp4")
        try await RecordingExport.concatenate([movie, movie], to: joined)
        let joinedDuration = try await AVURLAsset(url: joined).load(.duration)
        try require(abs(joinedDuration.seconds - duration.seconds * 2) < 0.15,
                    "Resumed segments must join into one playable timeline with no pause interval")
        let resumedGIF = folder.appendingPathComponent("resumed.gif")
        try await RecordingExport.gif(from: joined, to: resumedGIF)
        let resumedSource = CGImageSourceCreateWithURL(resumedGIF as CFURL, nil)!
        try require(CGImageSourceGetCount(resumedSource) >= count * 2 - 1,
                    "GIF conversion must include every resumed segment")
    }

    static func imageTranslationLayoutAndPlan() async throws {
        let size = CGSize(width: 1000, height: 500)
        func block(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> OCRTextBlock {
            OCRTextBlock(text: text, box: CGRect(x: x / size.width, y: y / size.height,
                                                 width: width / size.width, height: 20 / size.height))
        }
        let segments = ImageTextLayout.segments(from: [
            block("the next line of the paragraph.", 40, 414, 420),
            block("This is a long sentence that wraps onto", 40, 440, 600),
            block("Check for updates", 700, 440, 150),
            block("Download automatically", 700, 414, 190),
            block("• First item that is long enough to wrap", 40, 300, 600),
            block("• Second item", 40, 274, 200),
            block("Name", 40, 200, 80),
            block("Status", 500, 200, 100),
            block("这是一个很长的中文句子需要换行显示在", 40, 120, 380),
            block("下一行继续。", 40, 94, 120),
            block("   ", 40, 20, 100)
        ], imageSize: size)
        try require(segments.map(\.text) == [
            "This is a long sentence that wraps onto the next line of the paragraph.",
            "Check for updates", "Download automatically",
            "• First item that is long enough to wrap", "• Second item",
            "Name", "Status",
            "这是一个很长的中文句子需要换行显示在下一行继续。"
        ], "Wrapped lines must join while labels, list items and columns stay apart: \(segments.map(\.text))")
        try require(segments[0].lines.count == 2 && abs(segments[0].bounds.minY - 414) < 0.01 &&
                    abs(segments[0].bounds.maxX - 640) < 0.01 && !segments[0].centered,
                    "A paragraph must cover every one of its lines")
        let centered = ImageTextLayout.segments(from: [
            block("A centered title that is long enough", 200, 440, 600),
            block("and its second line", 350, 414, 300)
        ], imageSize: size)
        try require(centered.count == 1 && centered[0].centered,
                    "Centered wrapped lines must stay one centered paragraph")
        try require(ImageTextLayout.joined(["inter-", "national", "trade"]) == "international trade" &&
                    ImageTextLayout.startsListItem("1. Item") && ImageTextLayout.startsListItem("(2) Item") &&
                    !ImageTextLayout.startsListItem("3.14 is pi") && !ImageTextLayout.startsListItem("Apple"),
                    "Hyphenated words must rejoin, and only real list markers start an item")

        func plainSegments(_ texts: [String]) -> [ImageTextSegment] {
            texts.map { ImageTextSegment(text: $0, lines: [CGRect(x: 0, y: 0, width: 200, height: 20)]) }
        }
        let toChinese = ImageTranslationPlanner.plan(
            plainSegments(["Check for updates automatically", "Download in the background", "Settings"]),
            preferredTarget: "zh-Hans")
        try require(toChinese.target == "zh-Hans" &&
                    toChinese.groups == [ImageTranslationGroup(source: "en", indices: [0, 1, 2])],
                    "English must go to the preferred language: \(toChinese)")
        let toEnglish = ImageTranslationPlanner.plan(plainSegments(["检查更新", "自动下载更新", "设置"]),
                                                     preferredTarget: "zh-Hans")
        try require(toEnglish.target == "en" && toEnglish.groups.map(\.indices) == [[0, 1, 2]] &&
                    toEnglish.groups.first?.source.hasPrefix("zh") == true,
                    "Chinese must go to English: \(toEnglish)")
        let partial = ImageTranslationPlanner.plan(
            plainSegments(["Check for updates automatically", "检查更新", "2026-12-07 42%"]), preferredTarget: "zh-Hans")
        try require(partial.target == "zh-Hans" &&
                    partial.groups == [ImageTranslationGroup(source: "en", indices: [0])],
                    "Text already in the target language and numbers must stay as they are: \(partial)")
        try require(ImageTranslationPlanner.plan(plainSegments(["2026-12-07", "42%"]), preferredTarget: "zh-Hans").isEmpty,
                    "An image with only numbers has nothing to translate")
        try require(ImageTranslationPlanner.script(of: "設定を開く") == .kana &&
                    ImageTranslationPlanner.script(of: "설정") == .hangul &&
                    ImageTranslationPlanner.script(of: "42%") == nil,
                    "Kana, Hangul and digits must be told apart")
    }

    static func imageTranslationAIBatches() async throws {
        let items = [ImageTranslationItem(index: 3, text: "Hello\nworld"), ImageTranslationItem(index: 7, text: "Menu")]
        try require(ImageTranslationAI.prompt(items) == "[[1]] Hello world\n[[2]] Menu",
                    "Segments must be numbered in order, one line each")
        let parsed = ImageTranslationAI.parse("[[1]] 你好 世界\n[[2]]: 菜单\n续行\n\n[[ 3 ]] 好")
        try require(parsed == [1: "你好 世界", 2: "菜单 续行", 3: "好"],
                    "Markers, stray punctuation and wrapped answers must parse: \(parsed)")
        let many = (0..<45).map { ImageTranslationItem(index: $0, text: "Item \($0)") }
        let long = (0..<3).map { ImageTranslationItem(index: $0, text: String(repeating: "a", count: 1_000)) }
        try require(ImageTranslationAI.chunks(many).map(\.count) == [40, 5] &&
                    ImageTranslationAI.chunks(long).map(\.count) == [1, 1, 1],
                    "Requests must stay within the item and character limits")

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MockAIURLProtocol.self]
        var bodies: [String] = []
        MockAIURLProtocol.handler = { request in
            bodies.append(String(data: requestBodyData(request), encoding: .utf8) ?? "")
            // The first answer drops segment 2, so it is asked for on its own.
            let content = bodies.count == 1 ? "[[1]] 检查更新\n[[3]] 菜单" : "自动下载"
            let data = try! JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["role": "assistant", "content": content]]]
            ])
            return (200, data)
        }
        defer { MockAIURLProtocol.handler = nil }
        let output = try await ImageTranslationAI.translate(
            [ImageTranslationItem(index: 0, text: "Check for updates"),
             ImageTranslationItem(index: 1, text: "Download automatically"),
             ImageTranslationItem(index: 4, text: "Menu")],
            source: "en", target: "zh-Hans",
            configuration: AITranslationConfiguration(baseURL: "https://api.example.com/v1", model: "test-model",
                                                       instructions: "Keep product names"),
            apiKey: "test-key", service: AITranslationService(session: URLSession(configuration: sessionConfiguration)))
        try require(output.translations == [0: "检查更新", 1: "自动下载", 4: "菜单"] && output.api == .openAIChat,
                    "Every segment must come back under its own index: \(output.translations)")
        try require(bodies.count == 2 && bodies[0].contains("[[1]] Check for updates") &&
                    bodies[0].contains("[[3]] Menu") && bodies[0].contains("numbered segments") &&
                    bodies[0].contains("Keep product names"),
                    "One request must carry the markers, the batch rules and the user's instructions")
        try require(!bodies[1].contains("[[") && bodies[1].contains("Download automatically"),
                    "A dropped segment must be asked for on its own, without markers")
    }

    static func imageTranslationRendererPixels() async throws {
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let light = translationFixture(background: white, ink: CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        let lightColors = try requireValue(
            ImageTranslationRenderer.colors(in: light.text.insetBy(dx: -3, dy: -3), of: light.image),
            "Colours must be sampled")
        try require(lightColors.background.luminance > 0.95 && lightColors.text.luminance < 0.05,
                    "A light screenshot must get a light cover and dark ink")
        let dark = translationFixture(background: CGColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1), ink: white)
        let darkColors = try requireValue(
            ImageTranslationRenderer.colors(in: dark.text.insetBy(dx: -3, dy: -3), of: dark.image),
            "Colours must be sampled")
        try require(darkColors.background.luminance < 0.05 && darkColors.text.luminance > 0.8,
                    "A dark screenshot must get a dark cover and light ink")

        let segment = ImageTextSegment(text: "Hello world", lines: [light.text])
        let output = try requireValue(ImageTranslationRenderer.render(
            light.image, patches: [ImageTranslationPatch(segment: segment, translation: "你好世界")],
            language: "zh-Hans"), "The translation must render")
        try require(output.width == light.image.width && output.height == light.image.height,
                    "Rendering must keep the pixel size")
        let before = rgbaBytes(light.image), after = rgbaBytes(output)
        let width = output.width, height = output.height
        let nearby = light.text.insetBy(dx: -8, dy: -8)
        var changedElsewhere = 0, changedInText = 0, inkInText = 0, lightInText = 0, textPixels = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = ((height - 1 - y) * width + x) * 4
                let changed = before[offset..<offset + 4] != after[offset..<offset + 4]
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                guard nearby.contains(point) else {
                    if changed { changedElsewhere += 1 }
                    continue
                }
                guard light.text.contains(point) else { continue }
                textPixels += 1
                if changed { changedInText += 1 }
                let sum = Int(after[offset]) + Int(after[offset + 1]) + Int(after[offset + 2])
                if sum < 200 { inkInText += 1 }
                if sum > 720 { lightInText += 1 }
            }
        }
        let squareOffset = ((height - 1 - Int(light.square.midY)) * width + Int(light.square.midX)) * 4
        let squareColor = after[squareOffset..<squareOffset + 3].map(Int.init)
        try require(changedElsewhere == 0 && squareColor[0] > 200 && squareColor[1] < 80 && squareColor[2] < 80,
                    "Pixels away from the text, such as the red square, must not change (\(changedElsewhere))")
        try require(changedInText > 20 && inkInText > 10 && lightInText * 2 > textPixels,
                    "The original words must be covered with the background and the translation drawn in ink")
        let untouched = try requireValue(ImageTranslationRenderer.render(light.image, patches: [], language: "en"),
                                         "An image without patches must still render")
        try require(rgbaBytes(untouched) == before, "Rendering without patches must not change any pixel")
    }

    static func imageTranslationInkMetrics() async throws {
        // The size comes from the glyphs, however tightly or loosely Vision boxed them.
        let hello = translationFixture(background: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                                       ink: CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        let boxes = [
            hello.text,
            CGRect(x: hello.text.minX - 3, y: hello.text.minY - 6,
                   width: hello.text.width + 6, height: hello.text.height + 16),
            hello.text.insetBy(dx: 1, dy: 2)
        ]
        var ems: [CGFloat] = []
        for box in boxes {
            let line = try requireValue(ImageTranslationRenderer.inkLine(box, text: "Hello world", of: hello.image),
                                        "The glyphs must be found from the box \(box)")
            ems.append(line.em)
            try require(abs(line.ink.minX - hello.text.minX) <= 2 && abs(line.ink.maxX - hello.text.maxX) <= 2
                        && abs(line.ink.minY - hello.text.minY) <= 2 && abs(line.ink.maxY - hello.text.maxY) <= 2,
                        "The cover must hug the glyphs: \(line.ink) for glyphs \(hello.text)")
            try require(!line.bold, "Regular Helvetica must not be read as bold")
        }
        try require(ems.allSatisfy { abs($0 - 22) <= 2.5 } && (ems.max() ?? 0) - (ems.min() ?? 0) <= 1.5,
                    "22 px text must measure about 22 px however it is boxed: \(ems)")

        // Weight: regular and bold Helvetica.
        let regular = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let bold = CTFontCreateCopyWithSymbolicTraits(regular, 24, nil, .traitBold, .traitBold) ?? regular
        try require(CTFontGetSymbolicTraits(bold).contains(.traitBold), "The fixture needs a bold Helvetica")
        let weights = inkFixture(width: 320, height: 140, lines: [
            ("Ocean lookout", regular, CGPoint(x: 20, y: 90)),
            ("Ocean lookout", bold, CGPoint(x: 20, y: 30))
        ])
        let measured = try weights.glyphs.map { glyphs in
            try requireValue(ImageTranslationRenderer.inkLine(glyphs.insetBy(dx: -3, dy: -4), text: "Ocean lookout",
                                                              of: weights.image), "Each weight must be measured")
        }
        try require(!measured[0].bold && measured[1].bold,
                    "Bold text must be told from regular text: \(measured.map(\.bold))")
        try require(measured.allSatisfy { abs($0.em - 24) <= 2.5 }, "24 px text must measure about 24 px: \(measured.map(\.em))")

        // CJK characters reach from below the baseline to near the top of the em.
        let cjkFont = CTFontCreateUIFontForLanguage(.system, 30, "zh-Hans" as CFString) ?? regular
        let cjk = inkFixture(width: 240, height: 90, lines: [("海洋瞭望", cjkFont, CGPoint(x: 20, y: 30))])
        let cjkLine = try requireValue(ImageTranslationRenderer.inkLine(cjk.glyphs[0].insetBy(dx: -3, dy: -4),
                                                                        text: "海洋瞭望", of: cjk.image),
                                       "Chinese text must be measured")
        try require(cjkLine.wide && abs(cjkLine.em - 30) <= 3, "30 px Chinese text must measure about 30 px: \(cjkLine.em)")

        // A red frame around the words stays, even where Vision's box overlaps it.
        let red = CGColor(red: 0.85, green: 0.25, blue: 0.18, alpha: 1)
        let frame = CGRect(x: 24, y: 40, width: 260, height: 40)
        let framed = inkFixture(width: 320, height: 120, lines: [("Ocean lookout", regular, CGPoint(x: 32, y: 52))],
                                strokes: [(frame, red)])
        let words = framed.glyphs[0]
        let looseBox = CGRect(x: words.minX - 4, y: 38, width: words.width + 8, height: words.maxY + 3 - 38)
        let framedOutput = try requireValue(ImageTranslationRenderer.render(
            framed.image, patches: [ImageTranslationPatch(
                segment: ImageTextSegment(text: "Ocean lookout", lines: [looseBox], lineTexts: ["Ocean lookout"]),
                translation: "海洋瞭望")], language: "zh-Hans"), "The framed label must render")
        let framedBefore = rgbaBytes(framed.image), framedAfter = rgbaBytes(framedOutput)
        var borderPixels = 0, changedBorder = 0, changed = 0
        for offset in stride(from: 0, to: framedBefore.count, by: 4) {
            if framedBefore[offset..<offset + 4] != framedAfter[offset..<offset + 4] { changed += 1 }
            guard framedBefore[offset] > 150, framedBefore[offset + 1] < 150, framedBefore[offset + 2] < 130 else { continue }
            borderPixels += 1
            if framedBefore[offset..<offset + 4] != framedAfter[offset..<offset + 4] { changedBorder += 1 }
        }
        try require(borderPixels > 500 && changedBorder == 0 && changed > 200,
                    "Only the words may change, never the frame (\(changedBorder) of \(borderPixels) frame pixels changed)")

        // A label centred in a button stays centred; a left-aligned one keeps its left edge.
        let labelFont = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        let button = CGRect(x: 80, y: 30, width: 160, height: 44)
        let cancel = glyphBounds("Cancel", font: labelFont)
        let buttonImage = inkFixture(width: 320, height: 110, lines: [
            ("Cancel", labelFont, CGPoint(x: (button.midX - cancel.midX).rounded(), y: (button.midY - cancel.midY).rounded()))
        ], strokes: [(button, CGColor(red: 0.55, green: 0.58, blue: 0.62, alpha: 1))])
        let settings = inkFixture(width: 320, height: 100, lines: [("Settings", labelFont, CGPoint(x: 40, y: 40))])
        for (fixture, original, translation, centered) in [(buttonImage, "Cancel", "取消", true),
                                                           (settings, "Settings", "设置", false)] {
            let glyphs = fixture.glyphs[0]
            let output = try requireValue(ImageTranslationRenderer.render(
                fixture.image, patches: [ImageTranslationPatch(
                    segment: ImageTextSegment(text: original, lines: [glyphs.insetBy(dx: -3, dy: -4)],
                                              lineTexts: [original]),
                    translation: translation)], language: "zh-Hans"), "\(original) must render")
            let region = centered ? button.insetBy(dx: 4, dy: 4) : glyphs.insetBy(dx: -30, dy: -12)
            let before = try requireValue(darkBounds(fixture.image, in: region), "\(original) must be drawn")
            let after = try requireValue(darkBounds(output, in: region), "\(translation) must be drawn")
            if centered {
                try require(abs(after.midX - before.midX) <= 3 && abs(after.midY - before.midY) <= 3,
                            "A centred label must stay centred: \(after) for \(before)")
            } else {
                try require(abs(after.minX - before.minX) <= 3 && abs(after.midY - before.midY) <= 3,
                            "A left-aligned label must keep its left edge: \(after) for \(before)")
            }
        }

        // How far letters reach, in ems.
        let ocean = try requireValue(ImageTranslationRenderer.reach(of: "Ocean"), "Letters must have a reach")
        let lower = try requireValue(ImageTranslationRenderer.reach(of: "mmm"), "Letters must have a reach")
        let descending = try requireValue(ImageTranslationRenderer.reach(of: "gap"), "Letters must have a reach")
        let chinese = try requireValue(ImageTranslationRenderer.reach(of: "你好"), "Characters must have a reach")
        try require(ocean.top == 0.72 && ocean.bottom == 0 && !ocean.wide && lower.top == 0.52
                    && descending.bottom == 0.19 && chinese.wide && ImageTranslationRenderer.reach(of: "...") == nil,
                    "Reach must follow capitals, x-height, descenders and CJK")
    }

    static func imageTranslationRowStyles() async throws {
        func helvetica(_ size: CGFloat) -> CTFont { CTFontCreateWithName("Helvetica" as CFString, size, nil) }
        let bold = CTFontCreateCopyWithSymbolicTraits(helvetica(22), 22, nil, .traitBold, .traitBold) ?? helvetica(22)
        let lines: [(text: String, font: CTFont, origin: CGPoint)] = [
            // A header row whose cells measure slightly differently.
            ("Waypoint", helvetica(20), CGPoint(x: 20, y: 110)),
            ("Distance", helvetica(21), CGPoint(x: 200, y: 110)),
            ("Note", helvetica(22), CGPoint(x: 380, y: 110)),
            // A body row with a bold first column.
            ("North gate", bold, CGPoint(x: 20, y: 40)),
            ("0.0 km", helvetica(22), CGPoint(x: 200, y: 40)),
            ("Trailhead", helvetica(22), CGPoint(x: 380, y: 40)),
            // A much larger label on the header's baseline.
            ("Total", helvetica(32), CGPoint(x: 520, y: 110))
        ]
        let fixture = inkFixture(width: 640, height: 170, lines: lines)
        let segments = zip(lines, fixture.glyphs).map { line, glyphs in
            ImageTextSegment(text: line.text, lines: [glyphs.insetBy(dx: -3, dy: -4)], lineTexts: [line.text])
        }
        let styles = try ImageTranslationRenderer.styles(of: segments, in: fixture.image).map {
            try requireValue($0, "Every label must be measured")
        }
        try require(styles[0].em == styles[1].em && styles[1].em == styles[2].em && abs(styles[0].em - 21) <= 2
                    && !styles[0].bold && !styles[1].bold && !styles[2].bold,
                    "Cells of one row must share one size: \(styles.map(\.em))")
        try require(styles[3].bold && !styles[4].bold && !styles[5].bold && styles[4].em == styles[5].em,
                    "A bold column must stay bold beside regular cells: \(styles.map(\.bold))")
        try require(abs(styles[6].em - 32) <= 3, "A larger label must keep its own size: \(styles[6].em)")
    }

    static func imageTranslationEditorFlow() async throws {
        let suite = "Shiguang.ImageTranslationChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        defaults.set(false, forKey: "autoOCR.v2")
        let probe = ImageTranslationProbe()
        let english = [OCRTextBlock(text: "Check for updates", box: CGRect(x: 0.1, y: 0.55, width: 0.6, height: 0.2))]
        probe.blocks = english
        let model = AppModel(historyDirectory: folder, preferences: defaults, recognizeTextBlocks: { image in
            probe.recognizedImages.append(image)
            return probe.blocks
        })
        let host = UUID()

        // Languages that are not installed go to the toolbar that started the
        // run, whose session can show the system download prompt.
        model.translateInstalledAppleBatch = { _ in nil }
        model.acceptImage(sample(), title: "Translate")
        let original = try requireValue(model.image, "The draft must have an image")
        model.translateImageInPlace(hostID: host)
        try require(model.isTranslatingImage && model.activity == AppModel.imageTranslationActivity,
                    "原图翻译 must show progress while it runs")
        try await waitUntil("Uninstalled languages must reach the toolbar") { model.imageTranslationBatch != nil }
        let batch = try requireValue(model.imageTranslationBatch, "The batch must be published")
        try require(batch.hostID == host && batch.source == "en" && batch.target == "zh-Hans" &&
                    batch.items.map(\.text) == ["Check for updates"],
                    "English must be sent as one Simplified Chinese batch: \(batch)")
        model.completeImageTranslationBatch(UUID(), translations: [0: "旧结果"])
        try require(model.imageTranslationBatch?.id == batch.id, "A result for another batch must be ignored")
        model.completeImageTranslationBatch(batch.id, translations: [0: "检查更新"])
        try await waitUntil("The translated image must replace the draft") { !model.isTranslatingImage }
        let result = try requireValue(model.imageTranslation, "The translation must be kept with the original")
        try require(result.original === original && result.showsTranslation &&
                    model.image === result.translated && model.draftImage === result.translated &&
                    model.activity == nil && model.imageTranslationFeedback == nil,
                    "The draft must show the translated image and keep the original")
        try require(result.translated.pngData != original.pngData, "The translation must be painted into the image")
        try require(model.sourceText == "Check for updates" && model.translatedText == "检查更新" &&
                    model.sourceLanguage == "en" && model.targetLanguage == "zh-Hans",
                    "The recognized and translated text must stay with the capture")
        model.setImageTranslationVisible(false)
        try require(model.image === original && model.draftImage === original &&
                    model.imageTranslation?.showsTranslation == false, "显示原图 must bring back the original")
        model.translateImageInPlace(hostID: host)
        try require(!model.isTranslatingImage && model.image === result.translated &&
                    model.draftImage === result.translated, "Translating again must reuse the result")
        var copied: NSImage?
        model.publishImage = { copied = $0 }
        model.confirmDraft()
        try require(copied?.pngData == ImageRenderer.render(result.translated, marks: []).pngData,
                    "✅ must copy the translated image")

        model.acceptImage(sample(), title: "Cancel")
        let pending = try requireValue(model.image, "The draft must have an image")
        try require(model.imageTranslation == nil, "A new capture must drop the previous translation")
        model.translateImageInPlace(hostID: host)
        try await waitUntil("The run must wait for the toolbar") { model.imageTranslationBatch != nil }
        model.cancelImageTranslation()
        try require(!model.isTranslatingImage && model.imageTranslationBatch == nil && model.activity == nil &&
                    model.imageTranslation == nil && model.image === pending,
                    "Cancel must stop the run and leave the draft unchanged")
        try await Task.sleep(for: .milliseconds(30))
        try require(model.imageTranslationFeedback == nil && model.errorMessage == nil, "Cancelling must be silent")
        model.translateImageInPlace(hostID: host)
        try await waitUntil("The run must wait for the toolbar") { model.imageTranslationBatch != nil }
        model.discardDraft()
        try require(!model.isTranslatingImage && model.imageTranslationBatch == nil && model.activity == nil &&
                    model.image == nil, "Esc must stop the run together with the draft")

        // Installed languages are translated straight away.
        model.translateInstalledAppleBatch = { batch in
            probe.appleBatches.append(batch)
            return Dictionary(uniqueKeysWithValues: batch.items.map { ($0.index, "检查更新") })
        }
        model.acceptImage(sample(), title: "Installed", inlineRect: CGRect(x: 0, y: 0, width: 200, height: 100))
        model.translateImageInPlace(hostID: host)
        try await waitUntil("Installed languages must not need the toolbar") { !model.isTranslatingImage }
        try require(model.imageTranslation != nil && probe.appleBatches.count == 1 &&
                    model.imageTranslationBatch == nil, "Installed languages must be translated directly")
        model.updateCaptureRegion(sample(), rect: CGRect(x: 10, y: 10, width: 200, height: 100)) { $0 }
        try require(model.imageTranslation == nil, "Changing the selection must drop the old translation")

        // Mosaic keeps hiding its area from recognition; the marks stay editable.
        model.acceptImage(sample(pattern: true), title: "Private")
        let mosaic = Mark(tool: .mosaic, points: [UnitPoint(x: 0, y: 0), UnitPoint(x: 1, y: 1)], colorHex: "000000")
        model.addMark(mosaic)
        let clean = try requireValue(model.image?.cgImageValue, "The draft must have pixels")
        model.translateImageInPlace(hostID: host)
        try await waitUntil("Recognition must finish") { !model.isTranslatingImage }
        let recognized = try requireValue(probe.recognizedImages.last, "Recognition must run")
        try require(rgbaBytes(recognized) != rgbaBytes(clean) && model.marks == [mosaic] &&
                    model.imageTranslation != nil,
                    "Mosaic must hide its area from recognition and stay an editable mark")

        // A failed direct session falls back to the toolbar; a failed batch is reported.
        model.translateInstalledAppleBatch = { _ in throw URLError(.cannotLoadFromNetwork) }
        model.acceptImage(sample(), title: "Fallback")
        model.translateImageInPlace(hostID: host)
        try await waitUntil("A failed direct session must fall back to the toolbar") {
            model.imageTranslationBatch != nil
        }
        model.failImageTranslationBatch(try requireValue(model.imageTranslationBatch?.id, "Batch"),
                                        error: URLError(.notConnectedToInternet))
        try await waitUntil("A failed batch must end the run") { !model.isTranslatingImage }
        try require(model.imageTranslation == nil && model.activity == nil &&
                    model.imageTranslationFeedback?.hasPrefix(L("原图翻译失败")) == true,
                    "A failure must be reported over the translate button")

        let numbers = [OCRTextBlock(text: "2026-12-07 42%", box: CGRect(x: 0.1, y: 0.4, width: 0.5, height: 0.2))]
        for (blocks, message) in [([OCRTextBlock](), L("没有识别到文字")), (numbers, L("图片中的文字无需翻译"))] {
            probe.blocks = blocks
            model.acceptImage(sample(), title: "Feedback")
            model.translateImageInPlace(hostID: host)
            try await waitUntil("Recognition must finish") { !model.isTranslatingImage }
            try require(model.imageTranslation == nil && model.activity == nil &&
                        model.imageTranslationFeedback == message, "\(message) must appear over the button")
        }

        // AI translation needs a usable service, then sends one request.
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MockAIURLProtocol.self]
        var bodies: [String] = []
        MockAIURLProtocol.handler = { request in
            bodies.append(String(data: requestBodyData(request), encoding: .utf8) ?? "")
            let data = try! JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["role": "assistant", "content": "[[1]] 检查更新\n[[2]] 自动下载"]]]
            ])
            return (200, data)
        }
        defer { MockAIURLProtocol.handler = nil }
        model.translationProvider = .ai
        model.applyImportedAIConfiguration(api: .openAIChat, baseURL: "https://api.example.com/v1",
                                           model: "test-model", instructions: "")
        model.acceptImage(sample(), title: "AI")
        model.translateImageInPlace(hostID: host)
        try require(!model.isTranslatingImage && model.imageTranslationFeedback == L("请先填写 AI 服务的 API Key。"),
                    "AI translation without a key must ask for one instead of starting")
        model.applyLocalAIConfiguration(LocalAIConfiguration(api: .openAIChat, baseURL: "http://127.0.0.1:8765/v1",
                                                             model: "test-model", key: ""), from: .magpie)
        model.imageTranslationService = AITranslationService(session: URLSession(configuration: sessionConfiguration))
        probe.blocks = english + [OCRTextBlock(text: "Download automatically",
                                               box: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.2))]
        model.translateImageInPlace(hostID: host)
        try await waitUntil("AI 原图翻译 must finish") { !model.isTranslatingImage }
        try require(bodies.count == 1 && bodies[0].contains("[[2]] Download automatically") &&
                    model.imageTranslation != nil && model.translatedText == "检查更新\n自动下载" &&
                    model.imageTranslationBatch == nil,
                    "AI must translate every paragraph in one request: \(bodies.count) \(model.translatedText)")
    }

    static func main() async {
        var checks: [(String, () async throws -> Void)] = [
            ("legacy_history_and_text_roundtrip", legacyMarks),
            ("annotation_sizes_use_points", annotationPointSizes),
            ("annotation_marks_can_be_moved", annotationMarksCanBeMoved),
            ("selected_marks_delete_nudge_restyle_and_reedit", selectedAnnotationEditing),
            ("selecting_a_mark_adopts_its_style", selectingMarkAdoptsItsStyle),
            ("hovering_marks_shows_edit_pointer", hoveringMarksShowsEditPointer),
            ("eyedropper_samples_clicked_pixel", eyedropperSamplesClickedPixel),
            ("portrait_text_size_matches_points", textSizeMatchesPointsInPortraitImages),
            ("status_menu_key_equivalents", menuKeyEquivalents),
            ("toolbar_popover_keys_reach_canvas", toolbarPopoverKeysReachCanvas),
            ("tool_shortcuts_follow_toolbar_order", toolShortcutsFollowToolbarOrder),
            ("text_field_grows_with_content", textFieldGrowsWithContent),
            ("text_annotation_export_pixels", textPixels),
            ("mosaic_changes_only_selected_pixels", mosaicPixels),
            ("advanced_annotation_styles", advancedAnnotationStyles),
            ("fixed_ratio_selection_geometry", fixedAspectSelection),
            ("cursor_anchored_zoom_and_limits", zoomGeometry),
            ("editor_close_translation_undo_and_record_actions", editorActions),
            ("apple_translation_and_menu_bar_defaults", defaultPreferences),
            ("cancel_and_escape_dismiss_draft_windows", draftCancellationDismissesWindows),
            ("text_translation_requires_explicit_entry", textTranslationRequiresExplicitEntry),
            ("draft_commits_only_after_confirmation", draftCommitIsTransactional),
            ("recording_stop_review_cancel_and_confirmation", recordingConfirmation),
            ("selection_handles_bounds_and_toolbar_placement", screenSelectionGeometry),
            ("retina_crop_and_annotation_screen_anchors", retinaCropAndMarkAnchors),
            ("adjusted_selection_remains_draft_and_reaches_recording", adjustedSelectionStaysDraft),
            ("text_only_windows_and_detected_language_defaults", textWindowsAndLanguageDefaults),
            ("annotation_toolkit_redo_and_language_swap", annotationToolkitAndLanguageSwap),
            ("recording_dimensions_are_encodable", recordingDimensions),
            ("unsaved_recording_survives_relaunch", recordingDraftRecovery),
            ("manual_hotkey_input_parser", manualHotkeyInput),
            ("selected_text_translation", selectedTextTranslation),
            ("ocr_copy_closes_after_success", ocrCopyClosesAfterSuccess),
            ("ai_translation_request_contract", aiTranslationRequests),
            ("ai_model_discovery", aiModelDiscovery),
            ("local_ai_settings", localAISettings),
            ("ai_protocol_auto_fallback", aiProtocolAutoFallback),
            ("ai_translation_server_error", aiTranslationErrors),
            ("ai_protocol_compatibility", aiProtocolCompatibility),
            ("image_translation_layout_and_language_plan", imageTranslationLayoutAndPlan),
            ("image_translation_ai_batches", imageTranslationAIBatches),
            ("image_translation_renderer_pixels", imageTranslationRendererPixels),
            ("image_translation_ink_metrics", imageTranslationInkMetrics),
            ("image_translation_row_styles", imageTranslationRowStyles),
            ("image_translation_editor_flow", imageTranslationEditorFlow),
            ("toolbox_encoding_and_decoding", toolboxEncodingAndDecoding),
            ("launcher_codec_commands", launcherCodecCommands),
            ("variable_names_and_random_test_data", textToolboxGeneration)
        ]
        if !ProcessInfo.processInfo.arguments.contains("--skip-video") { checks.append(("playable_mp4_and_animated_gif_export", movieAndGIF)) }
        var failures = 0
        for (name, run) in checks {
            do { try await run(); print("PASS \(name)") }
            catch { failures += 1; print("FAIL \(name): \(error.localizedDescription)") }
        }
        print("\(checks.count - failures)/\(checks.count) editor feature checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
