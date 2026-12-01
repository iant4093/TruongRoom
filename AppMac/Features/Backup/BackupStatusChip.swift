import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

/// The toolbar's backup chip (S05b brief section 7.2): "Backing up… 42%" with Cancel while a
/// backup runs, "Catalog backed up (verified)" afterwards; separate from Saving/Saved. Its
/// accessibility value is `backup state=… id=… seq=…` for the XCUITest ledger. Editing continues.
///
/// AppKit, not SwiftUI: a SwiftUI container hosted in an `NSToolbarItem` did not expose its
/// accessibility value to XCUITest (S05b RU-1, phase 2: the chip existed but never reported
/// `state=complete` although the backup completed in 0.2 s). This view sets the value directly,
/// as the Develop canvas and grid cells do.
@MainActor
final class BackupStatusChipView: NSView {
    let scheduler: BackupScheduler
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let dismissButton = NSButton()
    private let stack = NSStackView()

    init(scheduler: BackupScheduler) {
        self.scheduler = scheduler
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        cancelButton.controlSize = .mini
        cancelButton.bezelStyle = .push
        cancelButton.target = self
        cancelButton.action = #selector(cancelBackup)
        cancelButton.setAccessibilityIdentifier("toolbar.backup.cancel")
        dismissButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Dismiss backup status")
        dismissButton.isBordered = false
        dismissButton.controlSize = .mini
        dismissButton.target = self
        dismissButton.action = #selector(dismissNotice)
        dismissButton.setAccessibilityIdentifier("toolbar.backup.dismiss")
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.alignment = .centerY
        for view in [spinner, label, cancelButton, dismissButton] as [NSView] { stack.addArrangedSubview(view) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("toolbar.backup")
        update()
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    /// The displayed text (also the accessibility label), for tests.
    var displayedText: String { label.stringValue }

    private func observe() {
        withObservationTracking {
            _ = scheduler.isRunning
            _ = scheduler.chipText
            _ = scheduler.notice
            _ = scheduler.accessibilityValue
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.update()
                    self.observe()
                }
            }
        }
    }

    private func update() {
        let running = scheduler.isRunning
        label.stringValue = scheduler.chipText ?? ""
        label.isHidden = scheduler.chipText == nil
        if running { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !running
        cancelButton.isHidden = !running
        dismissButton.isHidden = running || scheduler.notice == nil
        setAccessibilityLabel("Backup status: " + (scheduler.chipText ?? "idle"))
        setAccessibilityValue(scheduler.accessibilityValue)
        invalidateIntrinsicContentSize()
    }

    @objc private func cancelBackup() { scheduler.cancelBackup() }
    @objc private func dismissNotice() { scheduler.dismissNotice() }
}

/// The overdue / unavailable / failure banner above every workspace (brief section 7.3):
/// nonmodal, the same component as the save-failure banner, Dismiss snoozes it for 24 h.
struct BackupBannerView: View {
    let scheduler: BackupScheduler
    let controller: BackupUIController

    var body: some View {
        if let banner = scheduler.banner {
            ActionBannerRow(
                identifier: "backupBanner",
                symbol: banner.kind == .failed || banner.kind == .unavailable ? "externaldrive.badge.exclamationmark" : "clock.badge.exclamationmark",
                tint: banner.kind == .failed || banner.kind == .unavailable ? .orange : .yellow,
                message: banner.message,
                value: "kind=\(banner.kind.rawValue)" + (banner.code.map { " code=\($0.rawValue)" } ?? ""),
                actions: banner.actions.map { action in
                    ActionBannerRow.Action(id: action.rawValue, title: action.title) { controller.perform(action) }
                },
                dismiss: { scheduler.dismissBanner() }
            )
        }
    }
}
