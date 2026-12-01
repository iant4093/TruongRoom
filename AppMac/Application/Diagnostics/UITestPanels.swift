import AppKit
import PhotoContracts
import PhotoDomain

/// ADR-153 item 6 in the open and save panels of a UI-test run. Every panel of the app calls
/// ``prepare(_:start:)`` before it is shown and asks ``accepts(_:backup:)`` before its choice is used. In a
/// normal launch (no `…uitest-…` suite in the launch arguments) the first only sets the start folder it is
/// given and the second says yes.
@MainActor
enum UITestPanels {
    /// Set by the composition root of a UI-test run: refused choices go to its ledger and window too.
    static var reportRefusal: (@Sendable (String) -> Void)?

    /// Where the panel starts: in a normal launch `start`, when given. In a UI-test run `start` when it is an
    /// existing folder inside the root, else the root, else (no usable root) the app's own temporary folder:
    /// never a folder of the user's.
    static func prepare(_ panel: NSSavePanel, start: URL? = nil) {
        guard let locations = CompositionRoot.uiTestLocations() else {
            if let start { panel.directoryURL = start }
            return
        }
        func isFolder(_ url: URL) -> Bool {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &directory) && directory.boolValue
        }
        if let start, locations.isInside(start), isFolder(start) {
            panel.directoryURL = start
        } else if let root = locations.catalogs.rootURL {
            panel.directoryURL = root
        } else {
            panel.directoryURL = FileManager.default.temporaryDirectory
        }
    }

    /// False, after an alert that names the reason and the arguments, when a choice is outside what the
    /// run may use; the caller then does nothing with it. `backup`: a backup destination or restore
    /// source, which may also be on the run's named volume.
    static func accepts(_ urls: [URL], backup: Bool = false) -> Bool {
        guard let locations = CompositionRoot.uiTestLocations() else { return true }
        for url in urls {
            do {
                if backup { try locations.checkBackup(url) } else { try locations.check(url) }
            } catch {
                let diagnostic = (error as? PhotoError)?.safeDiagnostic ?? "UI-test mode: the location was refused"
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "This location is not part of the UI-test run."
                alert.informativeText = diagnostic
                alert.addButton(withTitle: "OK").setAccessibilityIdentifier("uiTestLocationRefused.ok")
                alert.window.setAccessibilityIdentifier("uiTestLocationRefused")
                reportRefusal?(diagnostic)
                alert.runModal()
                return false
            }
        }
        return true
    }

    static func accepts(_ url: URL, backup: Bool = false) -> Bool { accepts([url], backup: backup) }
}
