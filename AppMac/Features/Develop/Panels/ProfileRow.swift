import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The Profile row at the top of the Basic panel (S18b; S18 brief section 5): the camera profile
/// menu, its status line, the ⓘ popover and, for a photo whose look this copy does not include,
/// the one explicit command "Use Apple Native".
///
///     Profile     [ Faithful (matched)            ▾ ]  ⓘ
///                 Canon EOS R7 · project-made · unqualified
///
/// Every string and the menu's contents come from PhotoApplication's `CameraLookStatusText` and
/// PhotoDomain's `CameraLookText` (one place for the names, so the user's answers can change
/// them). Choosing an entry is one durable command and one history step. No Amount slider, no
/// hover preview and no Option diagnostic in v1 (docs/18, docs/28). The menu is an
/// `NSPopUpButton` so XCUITest can read it (docs/14).
@MainActor
@Observable
final class CameraProfilePanelModel {
    private(set) var menu: CameraProfileMenuModel
    private(set) var catalog: CameraLookCatalogSnapshot = .empty
    /// The last refusal (a look that cannot be chosen, a refused command).
    var note = ""
    var infoShown = false

    @ObservationIgnored weak var develop: DevelopController?
    @ObservationIgnored let popUp = ProfilePopUpButton()
    @ObservationIgnored private let looks: any CameraLookCatalogProviding
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var context: CameraProfileContext = .none
    @ObservationIgnored private var values: CameraLookValues = .identity
    @ObservationIgnored private var variant: VariantID?

    init(looks: any CameraLookCatalogProviding, ledger: FrameLedger?) {
        self.looks = looks
        self.ledger = ledger
        menu = CameraLookStatusText.menu(values: .identity, context: .none, catalog: .empty)
        popUp.onChoose = { [weak self] id in self?.choose(entryID: id, source: "menu") }
        popUp.show(menu)
    }

    /// Reads and verifies the looks of this copy once (off the main actor), at launch.
    func loadCatalog() async {
        catalog = await looks.catalog()
        ledger?.record("cameraLooks", [
            "looks": catalog.looks.map { $0.reference.token }, "testLooks": catalog.looks.filter(\.isTestLook).count,
            "refused": catalog.refused.map { "\($0.name): \($0.reason)" },
        ])
        rebuild()
        develop?.cameraLookCatalogChanged()
    }

    /// What this copy can do with the shown photo's look (the coverage line reads it).
    var resolution: CameraLookResolution { catalog.resolution(for: values) }

    /// Called by Develop whenever the active photo, its record, its inspection or its state changes.
    func update(variant: VariantID?, record: DevelopSourceRecord?, inspection: SourceInspection?) {
        if variant != self.variant { note = "" }
        self.variant = variant
        var updated = CameraProfileContext(record: variant == nil ? nil : record, inspection: inspection?.inspection)
        if let facts = inspection?.inspection.rendered {
            updated = CameraProfileContext(hasPhoto: updated.hasPhoto, make: updated.make, model: updated.model, providerID: updated.providerID,
                                           decoder: nil, isRendered: true, renderedProfileName: facts.profileName)
        }
        context = updated
        if let shown = develop?.shownValues, variant != nil {
            values = shown.cameraLook
        } else {
            values = record?.recipe?.cameraLook ?? .identity
        }
        rebuild()
    }

    /// Develop showed other values (an edit, undo/redo, a paste, a snapshot): the row follows.
    func valuesChanged(_ shown: DevelopValues) {
        guard shown.cameraLook != values else { return }
        values = shown.cameraLook
        rebuild()
    }

    private func rebuild() {
        menu = CameraLookStatusText.menu(values: values, context: context, catalog: catalog)
        popUp.show(menu)
    }

    /// A menu entry was chosen: one `edit.cameraLook` command, or the reason in the note.
    func choose(entryID: String, source: String) {
        guard let choice = menu.choices.first(where: { $0.id == entryID }) else { return rebuild() }
        guard !choice.isChecked else { return }
        if let reference = choice.selection.values.look, let look = catalog.looks.first(where: { $0.reference == reference }),
           let reason = CameraLookStatusText.refusal(look, context: context) {
            note = reason
            ledger?.record("cameraLookRefused", ["look": reference.token, "reason": reason, "source": source])
            NSSound.beep()
            return rebuild()
        }
        guard let develop, develop.submitCameraLook(choice.selection, source: source) else { return rebuild() }
        note = ""
    }

    /// "Use Apple Native" on a photo whose look is missing: one history step; the earlier
    /// revision stays in history.
    func useNative(source: String) {
        guard menu.offersUseNative, let develop else { return NSSound.beep() }
        if develop.submitCameraLook(.useNative, source: source) { note = "" }
    }

    /// The accessibility value of the row: what a test reads without opening the menu.
    var accessibilityValue: String {
        let entries = menu.entries.map { entry -> String in
            switch entry {
            case .header(let title): "[\(title)]"
            case .choice(_, let title, _, let isChecked): (isChecked ? "✓" : "") + title
            case .separator: "—"
            case .note(let title, let isChecked): (isChecked ? "✓" : "") + "(\(title))"
            }
        }
        return "selected=\(menu.selectedTitle); enabled=\(menu.isEnabled); entries=\(entries.joined(separator: "|"))"
    }
}

/// The Profile menu as an `NSPopUpButton` (accessibility identifier `develop.profile.menu`; its
/// value is the selected entry's title). Group headers are section headers, shown only for a
/// group that has an entry; a disabled line states why a camera has no look.
@MainActor
final class ProfilePopUpButton: NSPopUpButton {
    var onChoose: ((String) -> Void)?

    init() {
        super.init(frame: .zero, pullsDown: false)
        controlSize = .small
        font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        autoenablesItems = false
        target = self
        action = #selector(chosen(_:))
        (cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityIdentifier("develop.profile.menu")
        setAccessibilityLabel(CameraLookText.rowTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ProfilePopUpButton is created in code")
    }

    func show(_ model: CameraProfileMenuModel) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var selected: NSMenuItem?
        for entry in model.entries {
            switch entry {
            case .header(let title):
                menu.addItem(NSMenuItem.sectionHeader(title: title))
            case .separator:
                menu.addItem(.separator())
            case .choice(let id, let title, _, let isChecked):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = id
                item.identifier = NSUserInterfaceItemIdentifier("develop.profile.entry.\(id)")
                item.state = isChecked ? .on : .off
                menu.addItem(item)
                if isChecked { selected = item }
            case .note(let title, let isChecked):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.identifier = NSUserInterfaceItemIdentifier("develop.profile.entry.note")
                item.state = isChecked ? .on : .off
                menu.addItem(item)
                if isChecked { selected = item }
            }
        }
        if menu.items.isEmpty {
            let item = NSMenuItem(title: model.selectedTitle, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            selected = item
        }
        self.menu = menu
        if let selected { select(selected) }
        isEnabled = model.isEnabled
        toolTip = model.reason ?? "The camera profile of this photo"
        setAccessibilityValue(model.selectedTitle)
    }

    @objc private func chosen(_ sender: Any?) {
        guard let id = selectedItem?.representedObject as? String else { return }
        onChoose?(id)
    }
}

struct ProfileRowView: View {
    let develop: DevelopController

    var body: some View {
        if let model = develop.profilePanel {
            ProfileRowContent(model: model)
        }
    }
}

private struct ProfileRowContent: View {
    @Bindable var model: CameraProfilePanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(CameraLookText.rowTitle)
                    .font(Theme.secondaryFont.weight(.medium))
                    .foregroundStyle(.secondary)
                HostedAppKitView(view: model.popUp)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                Button {
                    model.infoShown.toggle()
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("About this profile")
                .popover(isPresented: $model.infoShown, arrowEdge: .trailing) { info }
                .accessibilityIdentifier("develop.profile.info")
                .accessibilityLabel("Profile information")
            }
            if !model.menu.statusLine.isEmpty {
                Text(model.menu.statusLine)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(model.menu.offersUseNative ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("develop.profile.status")
                    .accessibilityLabel("Profile status")
                    .accessibilityValue(model.menu.statusLine)
            }
            if model.menu.offersUseNative {
                Button(CameraLookText.useNativeTitle) { model.useNative(source: "button") }
                    .controlSize(.small)
                    .help("Switches this photo to Apple's native rendering as one history step; the earlier step stays in History")
                    .accessibilityIdentifier("develop.profile.useNative")
            }
            ForEach(model.menu.notices, id: \.self) { notice in
                Text(notice)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("develop.profile.notice")
                    .accessibilityValue(notice)
            }
            if !model.note.isEmpty {
                Text(model.note)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("develop.profile.note")
                    .accessibilityValue(model.note)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("develop.profile.row")
                .accessibilityValue(model.accessibilityValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.profile.row.group")
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.menu.infoLines, id: \.self) { line in
                Text(line)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("develop.profile.infoText")
        .accessibilityValue(model.menu.infoLines.joined(separator: "\n"))
    }
}
