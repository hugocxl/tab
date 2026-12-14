import TabMobileKit
import TabProtocol
import UIKit

/// A project's text, such as its goal, MEMORY.md or a memory note, full screen:
/// editable with Save, or read-only for a shared file. A new note asks for its
/// name above the text.
final class ProjectTextEditorViewController: UIViewController, UITextViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let original: String
    private let editable: Bool
    private let save: (_ name: String?, _ text: String) async throws -> Void
    private let textView = UITextView()
    private let nameField: UITextField?
    private var saving = false
    /// The most text the server keeps in one memory file.
    private let limit = ProjectConfig.maxMemory

    init(title: String, text: String, editable: Bool, nameField: Bool = false,
         save: @escaping (_ name: String?, _ text: String) async throws -> Void) {
        original = text
        self.editable = editable
        self.save = save
        self.nameField = nameField ? UITextField() : nil
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Whether a sheet of its own shows it, rather than a pushed screen.
    private var isSheetRoot: Bool { navigationController?.viewControllers.first === self }

    private var hasChanges: Bool {
        editable && (textView.text != original || !(nameField?.text ?? "").isEmpty)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never
        textView.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular))
        textView.adjustsFontForContentSizeCategory = true
        textView.text = original
        textView.isEditable = editable
        textView.delegate = self
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.autocapitalizationType = .sentences
        textView.accessibilityLabel = title
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)
        var top = view.safeAreaLayoutGuide.topAnchor
        if let nameField {
            nameField.placeholder = "Note name, such as decisions.md"
            nameField.text = ""
            nameField.font = .preferredFont(forTextStyle: .body)
            nameField.adjustsFontForContentSizeCategory = true
            nameField.autocapitalizationType = .none
            nameField.autocorrectionType = .no
            nameField.borderStyle = .roundedRect
            nameField.accessibilityLabel = "Note name"
            nameField.addAction(UIAction { [weak self] _ in self?.updateButtons() }, for: .editingChanged)
            nameField.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(nameField)
            NSLayoutConstraint.activate([
                nameField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
                nameField.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
                nameField.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
                nameField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            ])
            top = nameField.bottomAnchor
        }
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: top, constant: nameField == nil ? 0 : 8),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Above the keyboard, so the caret never hides beneath it.
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        if isSheetRoot {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.leave()
            })
        } else if editable {
            // Going back with unsaved text asks first.
            navigationItem.backAction = UIAction { [weak self] _ in self?.leave() }
        }
        updateButtons()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isSheetRoot { navigationController?.presentationController?.delegate = self }
        if editable {
            if let nameField { nameField.becomeFirstResponder() } else if original.isEmpty { textView.becomeFirstResponder() }
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        editable ? [UIKeyCommand(title: "Save", action: #selector(saveCommand), input: "s", modifierFlags: .command)] : nil
    }

    @objc private func saveCommand() { commit() }

    private func updateButtons() {
        isModalInPresentation = hasChanges || saving
        guard editable else {
            navigationItem.rightBarButtonItem = nil
            return
        }
        if saving {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
            return
        }
        let button = UIBarButtonItem(title: "Save", style: .prominent, target: self, action: #selector(saveCommand))
        button.isEnabled = canSave
        navigationItem.rightBarButtonItem = button
    }

    /// A change, within the limit, and a valid name when one is asked for.
    private var canSave: Bool {
        guard hasChanges, textView.text.utf8.count <= limit else { return false }
        guard let nameField else { return true }
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? ProjectFile.validateName(name)) != nil && !textView.text.isEmpty
    }

    func textViewDidChange(_ textView: UITextView) { updateButtons() }

    private func commit() {
        guard canSave, !saving else { return }
        saving = true
        updateButtons()
        let name = nameField.map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let text = textView.text ?? ""
        Task { [weak self] in
            guard let self else { return }
            do {
                try await save(name, text)
                saving = false
                close()
            } catch {
                saving = false
                updateButtons()
                showProjectError("Couldn't Save", error)
            }
        }
    }

    private func leave() {
        guard hasChanges else { return close() }
        confirmDiscard { [weak self] in self?.close() }
    }

    private func close() {
        if isSheetRoot {
            dismiss(animated: true)
        } else {
            navigationController?.popViewController(animated: true)
        }
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard !saving else { return }
        leave()
    }
}
