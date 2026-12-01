import AppKit
import PhotoDomain

/// TruongRoom ▸ Check for Updates… (ADR-157). One sheet that follows `UpdateFlow`. It never installs: the last step opens the
/// verified disk image and tells the user to drag TruongRoom into Applications.
@MainActor
final class UpdateSheetController: NSObject {
    static let shared = UpdateSheetController()

    /// UI-test launches (an app-scope preferences suite) never make a request.
    static func isEnabled(uiTestSuite: String?) -> Bool { uiTestSuite == nil }

    private var flow: UpdateFlow?
    private var panel: NSPanel?
    private weak var parent: NSWindow?
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let secondary = NSButton(title: "", target: nil, action: nil)
    private var primaryAction: (() -> Void)?

    /// `uiTestSuite` is `CompositionRoot.uiTestSuite`; when it is set the call does nothing at all.
    func begin(from window: NSWindow?, uiTestSuite: String?, makeTransport: () -> UpdateTransport = { URLSessionUpdateTransport() }) {
        guard Self.isEnabled(uiTestSuite: uiTestSuite) else { return }
        if panel != nil { return }
        let info = Bundle.main.infoDictionary
        let flow = UpdateFlow(
            transport: makeTransport(),
            runningVersion: info?["CFBundleShortVersionString"] as? String ?? "0.0.0",
            runningBuild: info?["CFBundleVersion"] as? String ?? "0")
        self.flow = flow
        parent = window
        buildPanel()
        flow.onChange = { [weak self] state in self?.render(state) }
        if let window { window.beginSheet(panel!) } else { panel?.makeKeyAndOrderFront(nil) }
        flow.check()
        render(flow.state)
    }

    private func buildPanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 220), styleMask: [.titled], backing: .buffered, defer: true)
        panel.title = "Check for Updates"
        panel.identifier = NSUserInterfaceItemIdentifier("updateSheet")
        panel.isReleasedWhenClosed = false
        title.font = .boldSystemFont(ofSize: 13)
        title.setAccessibilityIdentifier("update.title")
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.maximumNumberOfLines = 10
        detail.isSelectable = true
        detail.setAccessibilityIdentifier("update.detail")
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.setAccessibilityLabel("Download progress")
        progress.setAccessibilityIdentifier("update.progress")
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(primaryClicked)
        primary.setAccessibilityIdentifier("update.primary")
        secondary.bezelStyle = .rounded
        secondary.keyEquivalent = "\u{1b}"
        secondary.target = self
        secondary.action = #selector(secondaryClicked)
        secondary.setAccessibilityIdentifier("update.secondary")
        let buttons = NSStackView(views: [NSView(), secondary, primary])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [title, detail, progress, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [detail, progress, buttons] { view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: 460),
        ])
        panel.contentView = content
        self.panel = panel
    }

    @objc private func primaryClicked() { primaryAction?() }

    @objc private func secondaryClicked() {
        guard let flow else { return close() }
        if flow.isBusy {
            let wasChecking = flow.state == .checking
            flow.cancel()
            if wasChecking { close() }
            return
        }
        close()
    }

    private func close() {
        flow?.cancel()
        flow?.onChange = nil
        flow = nil
        if let panel {
            if let parent, parent.attachedSheet === panel { parent.endSheet(panel) } else { panel.orderOut(nil) }
        }
        panel = nil
    }

    private func show(_ heading: String, _ text: String, progress value: Double? = nil, primary p: String? = nil,
                      action: (() -> Void)? = nil, secondary s: String) {
        title.stringValue = heading
        detail.stringValue = text
        progress.isHidden = value == nil
        progress.doubleValue = value ?? 0
        primary.isHidden = p == nil
        primary.title = p ?? ""
        primaryAction = action
        secondary.title = s
        panel?.setAccessibilityLabel(heading)
        NSAccessibility.post(element: title, notification: .valueChanged)
    }

    private func render(_ state: UpdateState) {
        guard let flow else { return }
        switch state {
        case .idle, .checking:
            show("Checking for updates…", "Asking GitHub for the latest release. Nothing is sent but the request itself.", secondary: "Cancel")
        case .upToDate(let version):
            show("You're up to date", "TruongRoom \(version) is the latest release.", secondary: "OK")
        case .checkFailed(let failure):
            show("Couldn't check for updates", failure.userText, primary: "Open Releases Page",
                 action: { NSWorkspace.shared.open(UpdatePolicy.releasesPageURL) }, secondary: "OK")
        case .available(let release):
            let size = ByteCountFormatter.string(fromByteCount: release.imageSize, countStyle: .file)
            show("TruongRoom \(release.version.text) is available", "Size: \(size)\n\n\(release.notes)",
                 primary: "Download…", action: { flow.startDownload() }, secondary: "Not Now")
        case .downloading(let release, let fraction):
            show("Downloading TruongRoom \(release.version.text)…", "\(Int(fraction * 100)) %", progress: fraction, secondary: "Cancel")
        case .verifying(let release):
            show("Checking the download…", "Comparing the file with the release's SHA-256 checksum.", progress: 1, secondary: "Cancel")
            _ = release
        case .downloadFailed(let release, let failure):
            show("The download was not kept", failure.userText, primary: "Open Releases Page",
                 action: { NSWorkspace.shared.open(UpdatePolicy.releasesPageURL) }, secondary: "OK")
            _ = release
        case .ready(let release, let file):
            show("TruongRoom \(release.version.text) is downloaded and verified",
                 "Open the disk image, then drag TruongRoom into Applications, replacing the old one. macOS asks you to confirm "
                 + "the first time you open it because the app is not notarized. TruongRoom does not install anything itself.",
                 primary: "Open Disk Image", action: { NSWorkspace.shared.open(file) }, secondary: "Done")
        }
    }
}
