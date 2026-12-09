import Foundation

/// The SF Symbols of the sidebar chrome and pane headers.
public enum ChromeIcon: String, CaseIterable, Sendable {
    case panelLeft
    case panelRight
    case command
    case plusCircle
    case addRepository
    case globeBadgePlus
    case filter
    case clearField
    case terminal
    case code
    case file
    case gitBranch
    case globe
    case phone
    case chevronLeft
    case home
    case rotate
    case keyboard
    case appearance
    case camera
    case ellipsis
    case network
    case columns
    case rows
    case maximize
    case restore
    case close

    /// The SF Symbol drawn for this icon.
    public var symbolName: String {
        switch self {
        case .panelLeft: return "sidebar.left"
        case .panelRight: return "sidebar.right"
        case .command: return "command"
        case .plusCircle: return "plus.circle"
        case .addRepository: return "rectangle.stack.badge.plus"
        case .globeBadgePlus: return "safari"
        case .filter: return "line.3.horizontal.decrease.circle"
        case .clearField: return "xmark.circle"
        case .terminal: return "terminal"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .file: return "doc"
        case .gitBranch: return "arrow.triangle.branch"
        case .globe: return "globe"
        case .phone: return "iphone"
        case .chevronLeft: return "chevron.left"
        case .home: return "house"
        case .rotate: return "rotate.left"
        case .keyboard: return "keyboard"
        case .appearance: return "circle.lefthalf.filled"
        case .camera: return "camera"
        case .ellipsis: return "ellipsis"
        case .network: return "network"
        case .columns: return "rectangle.split.2x1"
        case .rows: return "rectangle.split.1x2"
        case .maximize: return "arrow.up.left.and.arrow.down.right"
        case .restore: return "arrow.down.right.and.arrow.up.left"
        case .close: return "xmark"
        }
    }
}
