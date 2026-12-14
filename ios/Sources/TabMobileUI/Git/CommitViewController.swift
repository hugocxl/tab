import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The commit box: a message, Amend, and Draft Message with Agent. Commit
/// takes the staged changes, or every change when none are staged.
final class CommitViewController: UIViewController, UITextViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let controller: SourceControlController
    private let text = UITextView()
    private let placeholder = UILabel()
    private let note = UILabel()
    private let amendSwitch = UISwitch()
    private var draftButton: UIButton!
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var drafting = false
    private var committing = false

    init(controller: SourceControlController) {
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
        title = "Commit"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .formSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        navigation.presentationController?.delegate = self
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.attemptDismiss()
        })
        let commit = UIBarButtonItem(title: "Commit", primaryAction: UIAction { [weak self] _ in self?.commit() })
        commit.style = .prominent
        navigationItem.rightBarButtonItem = commit

        note.font = .preferredFont(forTextStyle: .footnote)
        note.adjustsFontForContentSizeCategory = true
        note.textColor = .secondaryLabel
        note.numberOfLines = 0

        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.backgroundColor = .secondarySystemGroupedBackground
        text.layer.cornerRadius = 12
        text.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        text.delegate = self
        text.accessibilityLabel = "Commit message"
        placeholder.text = "Message"
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = .placeholderText
        placeholder.isAccessibilityElement = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        text.addSubview(placeholder)

        let amendLabel = UILabel()
        amendLabel.text = "Amend Last Commit"
        amendLabel.font = .preferredFont(forTextStyle: .body)
        amendLabel.adjustsFontForContentSizeCategory = true
        amendLabel.numberOfLines = 0
        amendSwitch.accessibilityLabel = "Amend Last Commit"
        amendSwitch.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .valueChanged)
        let amendRow = UIStackView(arrangedSubviews: [amendLabel, amendSwitch])
        amendRow.alignment = .center
        amendRow.spacing = 12
        amendRow.isHidden = controller.summary?.head == nil

        var draft = UIButton.Configuration.bordered()
        draft.title = "Draft Message with Agent"
        draft.image = AppIcon.sparkles.systemImage
        draft.imagePadding = 6
        draft.buttonSize = .large
        draftButton = UIButton(configuration: draft, primaryAction: UIAction { [weak self] _ in self?.draftMessage() })
        spinner.hidesWhenStopped = true

        let draftRow = UIStackView(arrangedSubviews: [draftButton, spinner, UIView()])
        draftRow.alignment = .center
        draftRow.spacing = 8

        let stack = UIStackView(arrangedSubviews: [note, text, draftRow, amendRow])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let guide = view.keyboardLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: guide.topAnchor, constant: -12),
            text.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            draftButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            placeholder.leadingAnchor.constraint(equalTo: text.leadingAnchor, constant: 13),
            placeholder.topAnchor.constraint(equalTo: text.topAnchor, constant: 12),
        ])
        let fill = text.heightAnchor.constraint(equalToConstant: 2000)
        fill.priority = .defaultLow
        fill.isActive = true
        refresh()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        text.becomeFirstResponder()
    }

    private var message: String { text.text ?? "" }

    private func refresh() {
        let changes = controller.changes
        let amend = amendSwitch.isOn
        navigationItem.rightBarButtonItem?.isEnabled = !drafting && !committing && changes.canCommit(message: message, amend: amend)
        placeholder.isHidden = !message.isEmpty
        draftButton.isEnabled = !drafting && !committing && !changes.isEmpty
        if !changes.rows(in: .conflicts).isEmpty {
            note.text = "Resolve the conflicts before committing."
        } else if amend {
            note.text = message.isEmpty ? "Amends the last commit, keeping its message." : "Amends the last commit with this message."
        } else if changes.isEmpty {
            note.text = "There are no changes to commit."
        } else if changes.commitsAll {
            note.text = "Nothing is staged, so this commits every change."
        } else {
            let count = changes.rows(in: .staged).count
            note.text = count == 1 ? "Commits 1 staged file." : "Commits \(count) staged files."
        }
        isModalInPresentation = !message.isEmpty
    }

    func textViewDidChange(_ textView: UITextView) { refresh() }

    private func draftMessage() {
        drafting = true
        spinner.startAnimating()
        draftButton.accessibilityValue = "Drafting"
        refresh()
        Task { [weak self] in
            guard let self else { return }
            do {
                let drafted = try await controller.draftCommitMessage()
                text.text = drafted
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                UIAccessibility.post(notification: .announcement, argument: "Message drafted")
            } catch {
                showError("Couldn't Draft a Message", error.localizedDescription)
            }
            drafting = false
            spinner.stopAnimating()
            draftButton.accessibilityValue = nil
            refresh()
        }
    }

    private func commit() {
        committing = true
        refresh()
        let message = message
        let amend = amendSwitch.isOn
        Task { [weak self] in
            guard let self else { return }
            if let failure = await controller.commit(message: message, amend: amend) {
                committing = false
                refresh()
                showError("Couldn't Commit", failure)
                return
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dismiss(animated: true)
        }
    }

    private func showError(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    /// Asks before throwing away a typed message.
    private func attemptDismiss() {
        guard !message.isEmpty else {
            dismiss(animated: true)
            return
        }
        let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Discard Message", style: .destructive) { [weak self] _ in self?.dismiss(animated: true) })
        alert.addAction(UIAlertAction(title: "Keep Editing", style: .cancel))
        alert.popoverPresentationController?.barButtonItem = navigationItem.leftBarButtonItem
        present(alert, animated: true)
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        attemptDismiss()
    }
}
