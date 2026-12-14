import TabConnection
import TabMobileKit
import TabProtocol
import UIKit

/// Formatting the project screens share.
enum ProjectFormat {
    /// What went wrong, without the protocol's codes.
    static func message(_ error: Error) -> String {
        if let error = error as? ClientError {
            switch error {
            case .invalid: return "That value is too long or holds characters it can't take."
            default: return error.description.prefix(1).uppercased() + error.description.dropFirst()
            }
        }
        return error.localizedDescription
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }
}

extension UIViewController {
    /// Shows `root` in its own navigation stack as a sheet, so it can push screens of its own.
    func presentProjectSheet(_ root: UIViewController, detents: [UISheetPresentationController.Detent] = [.large()]) {
        let navigation = UINavigationController(rootViewController: root)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = detents
            sheet.prefersGrabberVisible = detents.count > 1
        }
        (presentedViewController ?? self).present(navigation, animated: true)
    }

    /// Says why `what` failed.
    func showProjectError(_ what: String, _ error: Error) {
        showProjectMessage(what, ProjectFormat.message(error))
    }

    /// A plain alert with an OK button.
    func showProjectMessage(_ title: String, _ message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        (presentedViewController ?? self).present(alert, animated: true)
    }

    /// Asks before `action`, as the desktop's confirmation dialogs do.
    func confirmProjectAction(_ title: String, message: String?, confirm: String, destructive: Bool = true,
                              action: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: confirm, style: destructive ? .destructive : .default) { _ in action() })
        (presentedViewController ?? self).present(alert, animated: true)
    }

    /// Asks before closing a sheet with unsaved text; `discard` closes it.
    func confirmDiscard(discard: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Discard Changes", style: .destructive) { _ in discard() })
        alert.addAction(UIAlertAction(title: "Keep Editing", style: .cancel))
        alert.popoverPresentationController?.sourceItem = navigationItem.leftBarButtonItem
        present(alert, animated: true)
    }
}
