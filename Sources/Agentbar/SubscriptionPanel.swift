import AppKit
import AgentbarCore

final class SubscriptionPanelController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var load: (() throws -> [Subscription])?
    var save: (([Subscription]) throws -> Void)?
    var openBillingURL: ((URL) -> Void)?

    private var window: NSWindow?
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let reminderWarning = NSTextField(labelWithString: "Reminders off — notifications denied in System Settings")
    private let emptyState = NSTextField(labelWithString: "No subscriptions yet — click Add to track your first renewal")
    private lazy var editButton = NSButton(title: "Edit", target: self, action: #selector(editTapped))
    private lazy var pauseButton = NSButton(title: "Pause", target: self, action: #selector(pauseTapped))
    private lazy var deleteButton = NSButton(title: "Delete", target: self, action: #selector(deleteTapped))
    private lazy var billingButton = NSButton(title: "Open Billing Page", target: self, action: #selector(billingTapped))
    private var items: [Subscription] = []
    private var claudeMonthUSD: Double?
    private var loadFailed = false
    private weak var editorReminderField: NSTextField?
    private weak var editorReminderStepper: NSStepper?

    private lazy var currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    private lazy var dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private struct EditorValues {
        var name: String
        var amountCents: Int
        var cadence: BillingCadence
        var renewal: Date
        var storedRenewalAnchor: Date?
        var category: String?
        var billingURL: URL?
        var reminderDays: Int
    }

    func show(claudeMonthUSD: Double?) {
        self.claudeMonthUSD = claudeMonthUSD
        let panel = ensureWindow()
        reload()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showAddEditor(claudeMonthUSD: Double?) {
        show(claudeMonthUSD: claudeMonthUSD)
        beginAdding()
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "Agentbar · subscriptions"
        window.isReleasedWhenClosed = false
        window.center()

        for (id, title, width) in [
            ("name", "Subscription", 210.0),
            ("price", "Price", 100.0),
            ("cadence", "Cadence", 90.0),
            ("renewal", "Next renewal", 130.0),
            ("status", "Status", 80.0)
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.headerView = NSTableHeaderView()
        table.delegate = self
        table.dataSource = self
        table.allowsMultipleSelection = false
        table.usesAlternatingRowBackgroundColors = true
        table.target = self
        table.doubleAction = #selector(editTapped)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        emptyState.font = .systemFont(ofSize: 12)
        emptyState.textColor = .secondaryLabelColor
        emptyState.alignment = .center
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(emptyState)

        let add = NSButton(title: "Add", target: self, action: #selector(addTapped))

        let buttons = NSStackView(views: [add, editButton, pauseButton, deleteButton, billingButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        summary.font = .systemFont(ofSize: 12, weight: .medium)
        summary.lineBreakMode = .byTruncatingTail

        reminderWarning.font = .systemFont(ofSize: 11)
        reminderWarning.textColor = .systemOrange
        reminderWarning.lineBreakMode = .byTruncatingTail
        reminderWarning.isHidden = true

        let summaryRow = NSStackView(views: [summary, reminderWarning])
        summaryRow.orientation = .horizontal
        summaryRow.spacing = 12

        let root = NSStackView(views: [summaryRow, scroll, buttons])
        root.orientation = .vertical
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(root)
        window.contentView = content

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
            emptyState.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])

        updateRowActions()
        self.window = window
        return window
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row), let columnID = tableColumn?.identifier.rawValue else {
            return nil
        }
        let item = items[row]
        let value: String
        switch columnID {
        case "name":
            value = item.name
        case "price":
            value = usd(Decimal(item.amountCents))
        case "cadence":
            value = item.cadence == .monthly ? "Monthly" : "Yearly"
        case "renewal":
            value = dateFormatter.string(from: normalizedRenewalDate(for: item))
        case "status":
            value = item.isActive ? "Active" : "Paused"
        default:
            value = ""
        }

        let identifier = NSUserInterfaceItemIdentifier("cell-\(columnID)")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView(frame: .zero)
            cell.identifier = identifier
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingTail
            cell.addSubview(text)
            cell.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        cell.textField?.stringValue = value
        return cell
    }

    @objc private func addTapped() {
        beginAdding()
    }

    private func beginAdding() {
        guard ensureMutationAllowed() else { return }
        presentEditor(existing: nil)
    }

    @objc private func editTapped() {
        guard ensureMutationAllowed(), let index = selectedIndex else { return }
        presentEditor(existing: items[index])
    }

    @objc private func pauseTapped() {
        guard ensureMutationAllowed(), let index = selectedIndex else { return }
        var next = items
        next[index].isActive.toggle()
        _ = persistAndReload(next)
    }

    @objc private func deleteTapped() {
        guard ensureMutationAllowed(), let index = selectedIndex, let window else { return }
        let target = items[index]
        let alert = NSAlert()
        alert.messageText = "Delete \(target.name)?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        let confirmButton = alert.addButton(withTitle: "Delete")
        confirmButton.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            guard let idx = self.items.firstIndex(where: { $0.id == target.id }) else { return }
            var next = self.items
            next.remove(at: idx)
            _ = self.persistAndReload(next)
        }
    }

    @objc private func billingTapped() {
        guard let index = selectedIndex else { return }
        guard let url = items[index].billingURL else {
            showAlert(message: "No Billing URL", informative: "Selected subscription has no billing page URL.")
            return
        }
        openBillingURL?(url)
    }

    @objc private func reminderStepperChanged(_ sender: NSStepper) {
        editorReminderField?.stringValue = "\(sender.integerValue)"
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === editorReminderField else { return }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed) {
            editorReminderStepper?.integerValue = value
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateRowActions()
    }

    private func updateRowActions() {
        let index = selectedIndex
        let hasSelection = index != nil
        editButton.isEnabled = hasSelection
        pauseButton.isEnabled = hasSelection
        deleteButton.isEnabled = hasSelection
        billingButton.isEnabled = hasSelection
        if let index {
            pauseButton.title = items[index].isActive ? "Pause" : "Resume"
        } else {
            pauseButton.title = "Pause"
        }
    }

    private var selectedIndex: Int? {
        let row = table.selectedRow
        guard row >= 0, items.indices.contains(row) else { return nil }
        return row
    }

    private func reload() {
        do {
            let loaded = try (load?() ?? [])
            items = loaded
            loadFailed = false
            table.reloadData()
            updateRowActions()
            updateSummary()
        } catch {
            loadFailed = true
            table.reloadData()
            updateRowActions()
            updateSummary()
            showAlert(
                message: malformedRegistryMessage(for: error),
                informative: "Fix the registry and reopen the panel.\n\n\(error.localizedDescription)"
            )
        }
    }

    private func ensureMutationAllowed() -> Bool {
        guard !loadFailed else {
            showAlert(
                message: "Cannot Save While Registry Is Invalid",
                informative: "A malformed subscription registry was loaded. Fix it first to avoid overwriting data."
            )
            return false
        }
        return true
    }

    private func persistAndReload(_ nextItems: [Subscription]? = nil) -> Bool {
        guard ensureMutationAllowed() else { return false }
        let candidate = nextItems ?? items
        let previous = items
        let previousSelection = selectedIndex
        do {
            try save?(candidate)
            items = candidate
            table.reloadData()
            if let previousSelection, items.indices.contains(previousSelection) {
                table.selectRowIndexes(IndexSet(integer: previousSelection), byExtendingSelection: false)
            }
            updateRowActions()
            updateSummary()
            return true
        } catch {
            items = previous
            table.reloadData()
            updateRowActions()
            updateSummary()
            showAlert(message: "Failed to Save Subscriptions", informative: error.localizedDescription)
            return false
        }
    }

    private func updateSummary() {
        emptyState.isHidden = !items.isEmpty || loadFailed
        reminderWarning.isHidden = !SubscriptionNotifier.notificationsDenied
        if loadFailed {
            summary.stringValue = "Recurring —  ·  —  ·  Claude this month —  (load failed)"
            return
        }
        let monthlyCents = SubscriptionMath.monthlyEquivalentCents(items)
        let annualCents = SubscriptionMath.annualizedCents(items)
        let claudeText = claudeMonthUSD.map { usd(dollars: Decimal($0)) } ?? "—"
        summary.stringValue = "Recurring \(usd(monthlyCents)) / month  ·  \(usd(Decimal(annualCents))) / year  ·  Claude this month \(claudeText)"
    }

    private func reminderControls(days: Int) -> (field: NSTextField, row: NSStackView) {
        let reminderField = NSTextField(string: "\(days)")
        reminderField.alignment = .right
        reminderField.controlSize = .small
        reminderField.widthAnchor.constraint(equalToConstant: 48).isActive = true
        reminderField.delegate = self
        editorReminderField = reminderField

        let reminderStepper = NSStepper()
        reminderStepper.minValue = 0
        reminderStepper.maxValue = 90
        reminderStepper.increment = 1
        reminderStepper.integerValue = days
        reminderStepper.target = self
        reminderStepper.action = #selector(reminderStepperChanged(_:))
        editorReminderStepper = reminderStepper

        let reminderStack = NSStackView(views: [
            reminderField,
            reminderStepper,
            NSTextField(labelWithString: "days before")
        ])
        reminderStack.orientation = .horizontal
        reminderStack.spacing = 8
        reminderStack.alignment = .firstBaseline
        return (reminderField, reminderStack)
    }

    private func styleEditorGrid(_ grid: NSGridView) {
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.xPlacement = .fill
        for i in 0..<grid.numberOfRows { grid.row(at: i).yPlacement = .center }
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
    }

    private func presentEditor(existing: Subscription?) {
        guard let parent = window else { return }
        let initial = editorValues(for: existing)
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.title = existing == nil ? "Add Subscription" : "Edit Subscription"
        sheet.isReleasedWhenClosed = false

        let nameField = NSTextField(string: initial.name)
        let priceField = NSTextField(string: dollarsText(fromCents: initial.amountCents))
        let cadence = NSSegmentedControl(labels: ["Monthly", "Yearly"], trackingMode: .selectOne, target: nil, action: nil)
        cadence.selectedSegment = initial.cadence == .monthly ? 0 : 1

        let renewalPicker = NSDatePicker()
        renewalPicker.datePickerElements = .yearMonthDay
        renewalPicker.datePickerStyle = .textFieldAndStepper
        renewalPicker.dateValue = initial.renewal
        if existing == nil {
            renewalPicker.minDate = Calendar.current.startOfDay(for: Date())
        }

        let categoryField = NSTextField(string: initial.category ?? "")
        let billingField = NSTextField(string: initial.billingURL?.absoluteString ?? "")

        let (reminderField, reminderStack) = reminderControls(days: initial.reminderDays)

        let errorLabel = NSTextField(labelWithString: "")
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.maximumNumberOfLines = 2

        let grid = NSGridView(views: [
            [formLabel("Name"), nameField],
            [formLabel("Price (USD)"), priceField],
            [formLabel("Cadence"), cadence],
            [formLabel("Next renewal"), renewalPicker],
            [formLabel("Category"), categoryField],
            [formLabel("Billing URL"), billingField],
            [formLabel("Reminder"), reminderStack]
        ])
        styleEditorGrid(grid)

        let saveButton = ActionButton(title: "Save")
        saveButton.keyEquivalent = "\r"
        let cancelButton = ActionButton(title: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        let controls = NSStackView(views: [saveButton, cancelButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.distribution = .gravityAreas
        controls.spacing = 8

        let root = NSStackView(views: [grid, errorLabel, controls])
        root.orientation = .vertical
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(root)
        sheet.contentView = content
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        let closeSheet: () -> Void = { [weak self, weak parent, weak sheet] in
            self?.editorReminderField = nil
            self?.editorReminderStepper = nil
            guard let parent, let sheet else { return }
            parent.endSheet(sheet)
            sheet.orderOut(nil)
        }

        saveButton.onTap = { [weak self] in
            guard let self else { return }
            guard self.ensureMutationAllowed() else { return }
            errorLabel.stringValue = ""
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let amountCents = self.cents(from: priceField.stringValue) else {
                errorLabel.stringValue = "Price must be a positive amount up to $1,000,000 with at most two decimal places."
                return
            }
            let cadenceValue: BillingCadence = cadence.selectedSegment == 0 ? .monthly : .yearly
            let renewalDate = renewalPicker.dateValue
            let category = self.normalizedOptionalText(categoryField.stringValue)

            let billingURLText = billingField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let billingURL: URL?
            if billingURLText.isEmpty {
                billingURL = nil
            } else if let parsed = URL(string: billingURLText),
                      let scheme = parsed.scheme?.lowercased(),
                      scheme == "https" {
                billingURL = parsed
            } else {
                errorLabel.stringValue = "Billing URL must start with https://."
                return
            }

            guard let reminderDays = Int(reminderField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                errorLabel.stringValue = "Reminder must be between 0 and 90 days."
                return
            }

            do {
                try Subscription.validate(
                    name: name,
                    amountCents: amountCents,
                    nextRenewal: renewalDate,
                    reminderDays: reminderDays,
                    billingURL: billingURL
                )

                var candidate = self.items
                if var existing {
                    existing.name = name
                    existing.amountCents = amountCents
                    existing.cadence = cadenceValue
                    existing.nextRenewal = SubscriptionMath.editorRenewalDate(
                        selectedDate: renewalDate,
                        displayedNormalizedDate: initial.renewal,
                        storedRenewalAnchor: initial.storedRenewalAnchor
                    )
                    existing.category = category
                    existing.billingURL = billingURL
                    existing.reminderDays = reminderDays
                    if let idx = candidate.firstIndex(where: { $0.id == existing.id }) {
                        candidate[idx] = existing
                    } else {
                        candidate.append(existing)
                    }
                } else {
                    let newItem = Subscription(
                        name: name,
                        amountCents: amountCents,
                        cadence: cadenceValue,
                        nextRenewal: renewalDate,
                        category: category,
                        billingURL: billingURL,
                        reminderDays: reminderDays
                    )
                    candidate.append(newItem)
                }

                if self.persistAndReload(candidate) {
                    closeSheet()
                }
            } catch let validationError as SubscriptionValidationError {
                errorLabel.stringValue = validationError.localizedDescription
            } catch {
                errorLabel.stringValue = error.localizedDescription
            }
        }

        cancelButton.onTap = {
            closeSheet()
        }

        parent.beginSheet(sheet)
        sheet.makeFirstResponder(nameField)
    }

    private func editorValues(for existing: Subscription?) -> EditorValues {
        if let existing {
            let normalizedRenewal = normalizedRenewalDate(for: existing)
            return EditorValues(
                name: existing.name,
                amountCents: existing.amountCents,
                cadence: existing.cadence,
                renewal: normalizedRenewal,
                storedRenewalAnchor: existing.nextRenewal,
                category: existing.category,
                billingURL: existing.billingURL,
                reminderDays: existing.reminderDays
            )
        }
        return EditorValues(
            name: "",
            amountCents: 999,
            cadence: .monthly,
            renewal: Date(),
            storedRenewalAnchor: nil,
            category: nil,
            billingURL: nil,
            reminderDays: 3
        )
    }

    private func normalizedRenewalDate(for item: Subscription, now: Date = Date()) -> Date {
        SubscriptionMath.normalized(item, after: now).nextRenewal
    }

    private func normalizedOptionalText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func cents(from text: String) -> Int? {
        SubscriptionMath.parseCents(text)
    }

    private func usd(_ cents: Decimal) -> String {
        usd(dollars: cents / 100)
    }

    private func usd(dollars: Decimal) -> String {
        currencyFormatter.string(from: NSDecimalNumber(decimal: dollars)) ?? "$0.00"
    }

    private func dollarsText(fromCents cents: Int) -> String {
        let dollars = Decimal(cents) / 100
        return NSDecimalNumber(decimal: dollars).stringValue
    }

    private func malformedRegistryMessage(for error: Error) -> String {
        if error is DecodingError {
            return "Malformed Subscription Registry"
        }
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain, cocoa.code == CocoaError.fileReadCorruptFile.rawValue {
            return "Malformed Subscription Registry"
        }
        return "Failed to Load Subscriptions"
    }

    private func showAlert(message: String, informative: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: "OK")
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func formLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.alignment = .right
        return label
    }
}

private final class ActionButton: NSButton {
    var onTap: () -> Void = {}

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = true
        bezelStyle = .rounded
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        target = self
        action = #selector(fire)
    }

    @objc private func fire() {
        onTap()
    }
}
