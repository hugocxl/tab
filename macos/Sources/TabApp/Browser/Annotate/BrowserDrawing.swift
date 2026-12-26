import AppKit

/// What the user draws over a picture of the page, in the picture's points
/// from its top left.
struct BrowserDrawing: Equatable {
    enum Tool: Int, CaseIterable {
        case pen, rectangle, arrow, text

        var title: String {
            switch self {
            case .pen: return "Pen"
            case .rectangle: return "Box"
            case .arrow: return "Arrow"
            case .text: return "Text"
            }
        }
    }

    enum Ink: Int, CaseIterable {
        case red, orange, yellow, green, blue, black, white

        var color: NSColor {
            switch self {
            case .red: return NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
            case .orange: return NSColor(srgbRed: 1, green: 0.58, blue: 0, alpha: 1)
            case .yellow: return NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)
            case .green: return NSColor(srgbRed: 0.2, green: 0.78, blue: 0.35, alpha: 1)
            case .blue: return NSColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)
            case .black: return .black
            case .white: return .white
            }
        }

        var title: String { String(describing: self).capitalized }
    }

    enum Shape: Equatable {
        case pen([CGPoint])
        case rectangle(CGPoint, CGPoint)
        case arrow(CGPoint, CGPoint)
        case text(String, CGPoint)

        /// A click that never moved leaves nothing to see.
        var isVisible: Bool {
            switch self {
            case .pen(let points): return points.count > 1
            case .rectangle(let start, let end), .arrow(let start, let end): return hypot(end.x - start.x, end.y - start.y) > 3
            case .text(let text, _): return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    struct Mark: Equatable {
        var shape: Shape
        var ink: Ink
    }

    static let lineWidth: CGFloat = 3
    static let font = NSFont.systemFont(ofSize: 16, weight: .semibold)

    private(set) var marks: [Mark] = []
    var isEmpty: Bool { marks.isEmpty }

    mutating func add(_ shape: Shape, ink: Ink) {
        if shape.isVisible { marks.append(Mark(shape: shape, ink: ink)) }
    }

    mutating func undo() { _ = marks.popLast() }

    /// Draws `marks` in a flipped context whose units are the picture's points.
    static func draw(_ marks: [Mark]) {
        for mark in marks {
            mark.ink.color.setStroke()
            mark.ink.color.setFill()
            let path = NSBezierPath()
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            switch mark.shape {
            case .pen(let points):
                guard let first = points.first else { continue }
                path.move(to: first)
                for point in points.dropFirst() { path.line(to: point) }
                path.stroke()
            case .rectangle(let start, let end):
                path.appendRect(NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)))
                path.stroke()
            case .arrow(let start, let end):
                let angle = atan2(end.y - start.y, end.x - start.x)
                path.move(to: start)
                path.line(to: end)
                for side in [CGFloat.pi * 0.84, -CGFloat.pi * 0.84] {
                    path.move(to: end)
                    path.line(to: CGPoint(x: end.x + cos(angle + side) * 14, y: end.y + sin(angle + side) * 14))
                }
                path.stroke()
            case .text(let text, let origin):
                let halo: NSColor = mark.ink == .white || mark.ink == .yellow ? .black : .white
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: mark.ink.color]
                // A halo keeps the words readable over any page.
                (text as NSString).draw(at: origin, withAttributes: attributes.merging([.strokeColor: halo, .strokeWidth: 18]) { $1 })
                (text as NSString).draw(at: origin, withAttributes: attributes)
            }
        }
    }

    /// The picture with the marks on it: a PNG, or a JPEG when that is much smaller.
    func render(over picture: NSImage, maxWidth: Int = 1_600) throws -> (data: Data, type: String) {
        let size = picture.size
        guard let source = picture.cgImage(forProposedRect: nil, context: nil, hints: nil), size.width > 0, size.height > 0 else {
            throw BrowserScripts.Failure("The drawing could not be saved.")
        }
        let width = min(source.width, max(maxWidth, 1))
        let height = max(Int((CGFloat(width) * size.height / size.width).rounded()), 1)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw BrowserScripts.Failure("The drawing could not be saved.") }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / size.width, y: -CGFloat(height) / size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        Self.draw(marks)
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { throw BrowserScripts.Failure("The drawing could not be saved.") }
        let png = try BrowserImage.encode(image, format: .png, quality: 100, width: width)
        // Six of these must fit one message's attachments.
        guard png.count > 1_200_000 else { return (png, "png") }
        return (try BrowserImage.encode(image, format: .jpeg, quality: 82, width: width), "jpg")
    }
}

/// The page's picture, drawn on with the pointer.
final class BrowserDrawView: ThemedView, NSTextFieldDelegate {
    let picture: NSImage
    /// The address of the page in the picture.
    let url: String
    private(set) var drawing = BrowserDrawing() { didSet { needsDisplay = true; onChange?() } }
    var tool = BrowserDrawing.Tool.pen { didSet { commitText() } }
    var ink = BrowserDrawing.Ink.red { didSet { field?.textColor = ink.color } }
    var onChange: (() -> Void)?
    /// A key this view leaves to the annotator; returns whether it took it.
    var onKey: ((NSEvent) -> Bool)?
    private var live: BrowserDrawing.Shape? { didSet { needsDisplay = true } }
    private var field: NSTextField?
    private var fieldOrigin = CGPoint.zero
    /// Whether there is anything drawn, or being typed, to keep.
    var hasMarks: Bool { !drawing.isEmpty || field?.stringValue.isEmpty == false }

    init(picture: NSImage, url: String) {
        self.picture = picture
        self.url = url
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Drawing over the page")
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: tool == .text ? .iBeam : .crosshair)
    }

    /// Where the picture shows: whole, from the top, as wide as fits.
    private var pictureFrame: NSRect {
        guard picture.size.width > 0, picture.size.height > 0 else { return bounds }
        let scale = min(bounds.width / picture.size.width, bounds.height / picture.size.height)
        let size = NSSize(width: picture.size.width * scale, height: picture.size.height * scale)
        return NSRect(x: (bounds.width - size.width) / 2, y: 0, width: size.width, height: size.height)
    }

    private var scale: CGFloat { max(pictureFrame.width / max(picture.size.width, 1), 0.01) }

    private func point(_ event: NSEvent) -> CGPoint {
        let place = convert(event.locationInWindow, from: nil), frame = pictureFrame
        return CGPoint(x: min(max((place.x - frame.minX) / scale, 0), picture.size.width),
                       y: min(max((place.y - frame.minY) / scale, 0), picture.size.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.bg.withAlphaComponent(1).setFill()
        bounds.fill()
        let frame = pictureFrame
        picture.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: frame).addClip()
        let transform = NSAffineTransform()
        transform.translateX(by: frame.minX, yBy: frame.minY)
        transform.scale(by: scale)
        transform.concat()
        BrowserDrawing.draw(drawing.marks + (live.map { [BrowserDrawing.Mark(shape: $0, ink: ink)] } ?? []))
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        let start = point(event)
        if field != nil {
            commitText()
            window?.makeFirstResponder(self)
            return
        }
        window?.makeFirstResponder(self)
        switch tool {
        case .pen: live = .pen([start])
        case .rectangle: live = .rectangle(start, start)
        case .arrow: live = .arrow(start, start)
        case .text: beginText(at: start)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let end = point(event)
        switch live {
        case .pen(var points):
            points.append(end)
            live = .pen(points)
        case .rectangle(let start, _): live = .rectangle(start, end)
        case .arrow(let start, _): live = .arrow(start, end)
        case .text, nil: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let shape = live else { return }
        live = nil
        drawing.add(shape, ink: ink)
    }

    func undo() {
        if let field, !field.stringValue.isEmpty {
            field.stringValue = ""
            return
        }
        drawing.undo()
    }

    /// The picture and marks, with words still being typed.
    func render() throws -> (data: Data, type: String) {
        commitText()
        return try drawing.render(over: picture)
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isHiddenOrHasHiddenAncestor, window?.firstResponder === self,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.charactersIgnoringModifiers == "z" {
            undo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Text

    private func beginText(at origin: CGPoint) {
        let field = NSTextField(string: "")
        field.font = .systemFont(ofSize: max(BrowserDrawing.font.pointSize * scale, 9), weight: .semibold)
        field.textColor = ink.color
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.setAccessibilityLabel("Text on the drawing")
        fieldOrigin = origin
        let left = pictureFrame.minX + origin.x * scale
        field.frame = NSRect(x: left - 2, y: origin.y * scale, width: max(bounds.width - left, 60), height: field.fittingSize.height)
        addSubview(field)
        self.field = field
        window?.makeFirstResponder(field)
    }

    private func commitText() {
        guard let field else { return }
        self.field = nil
        let text = field.stringValue
        field.removeFromSuperview()
        drawing.add(.text(String(text.prefix(500)), fieldOrigin), ink: ink)
    }

    func controlTextDidChange(_ notification: Notification) { onChange?() }
    func controlTextDidEndEditing(_ notification: Notification) { commitText() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)) || selector == #selector(insertNewline(_:)) else { return false }
        if selector == #selector(cancelOperation(_:)) { field?.stringValue = "" }
        window?.makeFirstResponder(self)
        commitText()
        return true
    }
}
