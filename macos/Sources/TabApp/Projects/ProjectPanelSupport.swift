import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

// Pieces the project panels share: the request helper, the project they
// follow, coalesced reloads, and the themed card, row and text views they are built from.

extension ServerAPI {
    /// Sends a project request on this connection.
    func projectRequest(_ request: ProjectRequest) async throws -> ProjectReply {
        try await project(request)
    }

    /// Reads a project's snapshot.
    func projectSnapshot(_ request: ProjectRequest) async throws -> ProjectSnapshot {
        let reply = try await projectRequest(request)
        guard case .snapshot(let snapshot) = reply else { throw ClientError.unexpectedReply("project") }
        return snapshot
    }
}

/// The project a panel shows, and its server.
struct ProjectPanelTarget: Equatable {
    let id: RepositoryId
    let serverId: ServerId
    let directory: String

    /// The target for `project` when it is a project.
    init?(_ project: Repository?) {
        guard let project, project.isProject else { return nil }
        id = project.id
        serverId = project.serverId
        directory = project.directory.rawValue
    }
}

/// Runs a load at most once at a time: a request while one runs asks for one more
/// afterwards, so a burst of model changes costs two reads, not one each.
@MainActor
final class ProjectReloadCoalescer {
    private var running = false
    private var again = false
    private let load: @MainActor () async -> Void

    init(_ load: @escaping @MainActor () async -> Void) {
        self.load = load
    }

    func request() {
        guard !running else {
            again = true
            return
        }
        running = true
        Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        repeat {
            again = false
            await load()
        } while again
        running = false
    }
}

/// Formatting shared by the panels.
enum ProjectFormat {
    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    /// `1,234 / 16,000`.
    static func count(_ used: Int, of limit: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let used = formatter.string(from: NSNumber(value: used)) ?? "\(used)"
        let limit = formatter.string(from: NSNumber(value: limit)) ?? "\(limit)"
        return "\(used) / \(limit)"
    }

    /// `5 min ago`, `yesterday`.
    @MainActor
    static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// A server error without its protocol code.
    static func error(_ error: Error) -> String {
        NativeErrors.friendly(error, folder: false)
    }
}

/// A section of a project panel: its content on the sidebar's own fill, set off from the
/// section above by a hairline rather than drawn in a box.
final class ProjectCardView: ThemedView {
    let stack = NSStackView()
    private let separator = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.gutter
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 4, bottom: 14, right: 4)
        addSubview(stack)
        stack.pinEdges(to: self)
        layer?.addSublayer(separator)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Adds `view` stretched to the section's inner width.
    func add(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                    constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
    }

    func removeAll() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    /// The first section shown has nothing above it to set it apart from.
    private var isFirstShown: Bool {
        guard let siblings = (superview as? NSStackView)?.arrangedSubviews else { return false }
        return siblings.first { !$0.isHidden } === self
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? 2
        separator.frame = CGRect(x: 4, y: 0, width: max(bounds.width - 8, 0), height: 1 / scale)
        separator.isHidden = isFirstShown
        CATransaction.commit()
    }

    override func themeDidChange() {
        separator.backgroundColor = theme.separator.cgColor
        recolorProjectLabels(in: self, theme: theme)
    }
}

/// How a project panel's label is colored, so it follows the theme as it changes: its
/// section recolors every label with a role on each theme change.
enum ProjectLabelRole: String {
    case text = "project-label-text"
    case muted = "project-label-muted"

    @MainActor
    func color(_ theme: AppTheme) -> NSColor { self == .text ? theme.fg : theme.fgMuted }
}

/// A label colored by `role`, now and after every theme change.
@MainActor
func projectLabel(_ text: String, font: NSFont, role: ProjectLabelRole, theme: AppTheme) -> NSTextField {
    let label = makeLabel(text, font: font, color: role.color(theme))
    label.identifier = NSUserInterfaceItemIdentifier(role.rawValue)
    return label
}

/// Recolors the labels under `view` that have a role.
@MainActor
func recolorProjectLabels(in view: NSView, theme: AppTheme) {
    for subview in view.subviews {
        if let label = subview as? NSTextField, let raw = label.identifier?.rawValue, let role = ProjectLabelRole(rawValue: raw) {
            label.textColor = role.color(theme)
        }
        recolorProjectLabels(in: subview, theme: theme)
    }
}

/// A card's top line: a title on the left, then optional trailing views.
@MainActor
func projectCardHeader(_ title: String, theme: AppTheme, trailing: [NSView] = []) -> NSStackView {
    let label = projectLabel(title, font: AppFont.header, role: .text, theme: theme)
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let row = NSStackView(views: [label, spacer] + trailing)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 6
    return row
}

/// A muted wrapping line, for subtitles and hints.
@MainActor
func projectHint(_ text: String, theme: AppTheme) -> NSTextField {
    let label = projectLabel(text, font: AppFont.small, role: .muted, theme: theme)
    label.lineBreakMode = .byWordWrapping
    label.maximumNumberOfLines = 0
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
}

/// A row that highlights on hover, runs `onClick` and offers `menuProvider` on right-click.
class ProjectRowView: HoverView {
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    var isSelected = false { didSet { if isSelected != oldValue { updateFill() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Metrics.radiusLarge
        layer?.cornerCurve = .continuous
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func hoverDidChange() { updateFill() }
    override func themeDidChange() { updateFill() }

    func updateFill() {
        let fill: NSColor? = isSelected ? theme.sidebarSelection : (isHovered ? theme.hover : nil)
        layer?.backgroundColor = fill?.cgColor
    }
}

/// An `NSTextView` that saves on Command-S and reports losing focus.
final class ProjectTextView: NSTextView {
    var onSave: (() -> Void)?
    var onEndEditing: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "s", window?.firstResponder === self, let onSave {
            onSave()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onEndEditing?() }
        return resigned
    }
}

/// A themed multi-line text box: a rounded field with a placeholder, scrolling once
/// its text outgrows it.
final class ProjectTextBox: ThemedView, NSTextViewDelegate {
    let textView = ProjectTextView()
    private let scroll = NSScrollView()
    private let placeholder: NSTextField
    var onChange: ((String) -> Void)?
    /// Draws the box's own border and fill; off when it fills a whole panel.
    var drawsBox = true { didSet { themeDidChange() } }

    init(placeholder text: String, font: NSFont = AppFont.body) {
        placeholder = makeLabel(text, font: font)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Metrics.radiusLarge
        layer?.cornerCurve = .continuous
        textView.font = font
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = textView
        addSubview(scroll)
        scroll.pinEdges(to: self, insets: NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
        placeholder.isEnabled = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            placeholder.topAnchor.constraint(equalTo: topAnchor, constant: 8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var string: String {
        get { textView.string }
        set {
            guard textView.string != newValue else { return }
            textView.string = newValue
            updatePlaceholder()
        }
    }

    var isEditable: Bool {
        get { textView.isEditable }
        set { textView.isEditable = newValue }
    }

    var isEditing: Bool { window?.firstResponder === textView }

    func textDidChange(_ notification: Notification) {
        updatePlaceholder()
        onChange?(textView.string)
    }

    private func updatePlaceholder() {
        placeholder.isHidden = !textView.string.isEmpty
    }

    override func themeDidChange() {
        textView.textColor = theme.fg
        textView.insertionPointColor = theme.fg
        placeholder.textColor = theme.fgMuted
        layer?.backgroundColor = drawsBox ? theme.bg.cgColor : nil
        layer?.borderWidth = drawsBox ? Metrics.border : 0
        layer?.borderColor = theme.border.cgColor
    }
}

/// A small round status mark: a spinner, a colored dot or a check.
final class ProjectStatusMark: ThemedView {
    enum State: Equatable {
        case none, working, attention, failed, done
    }

    var state: State = .none { didSet { if state != oldValue { update() } } }
    private let spinner = Spinner(size: .mini)
    private let dot = NSView()
    private let check = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        for view in [spinner, dot, check] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 14),
            heightAnchor.constraint(equalToConstant: 14),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            check.widthAnchor.constraint(equalToConstant: 12),
            check.heightAnchor.constraint(equalToConstant: 12),
        ])
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func themeDidChange() { update() }

    private func update() {
        spinner.isHidden = state != .working
        dot.isHidden = state != .attention && state != .failed
        check.isHidden = state != .done
        dot.layer?.backgroundColor = (state == .failed ? theme.danger : theme.accent).cgColor
        check.image = AppIcon.check.image(size: 12, color: theme.fgMuted)
    }
}
