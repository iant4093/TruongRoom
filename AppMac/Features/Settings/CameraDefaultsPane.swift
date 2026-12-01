import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

/// Settings ▸ Camera Defaults (S18b; S18 brief section 3.3): one row per camera model that has a
/// look in this copy of the app, with a checkbox "Start new photos with <look>". Out of the box
/// every camera starts with Apple's native rendering. A change applies to photos imported from
/// then on; photos already in the catalog keep their look until "Apply Camera Default to
/// Selected". The file is app-wide (shared by all catalogs on this Mac), written durably.
struct CameraDefaultsPane: View {
    let model: CameraDefaultsController
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(CameraLookText.cameraDefaultsPaneTitle)
                .font(.headline)
            Text("New photos start with Apple's native rendering unless a camera is switched on here. Photos already in the catalog keep their look until you choose Photo ▸ Develop Settings ▸ \(CameraLookText.applyCameraDefaultMenuTitle).")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = model.notice {
                Text(notice)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.cameraDefaults.notice")
                    .accessibilityValue(notice)
            }
            if model.rows.isEmpty {
                Text(CameraLookText.cameraDefaultsPaneEmpty)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.cameraDefaults.empty")
            } else {
                ForEach(model.rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(isOn: Binding(get: { row.isOn }, set: { on in Task { await model.set(row, on: on) } })) {
                            Text("\(row.camera): \(row.title)")
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("settings.cameraDefaults.\(row.look.model)")
                        .accessibilityValue(row.isOn ? "on" : "off")
                        Text(CameraLookText.statusLine(row.look, decoder: nil))
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.cameraDefaults.done")
            }
        }
        .padding(16)
        .frame(width: 460, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.cameraDefaults")
    }
}

/// Presents the Camera Defaults pane as a sheet of the main window.
@MainActor
final class CameraDefaultsPaneController {
    let model: CameraDefaultsController
    private var sheet: NSWindow?

    init(model: CameraDefaultsController) {
        self.model = model
    }

    var canPresent: Bool { sheet == nil }

    func present(on window: NSWindow?) {
        guard sheet == nil, let window, window.attachedSheet == nil else { return NSSound.beep() }
        let hosting = NSHostingController(rootView: CameraDefaultsPane(model: model) { [weak self] in self?.dismiss() })
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.title = CameraLookText.cameraDefaultsPaneTitle
        sheet.setAccessibilityIdentifier("settings.cameraDefaults.window")
        self.sheet = sheet
        Task {
            // The file and the looks are read again each time the pane opens.
            await model.load()
            window.beginSheet(sheet) { _ in }  // the completion form (inside a Task the bare call is the async overload)
        }
    }

    func dismiss() {
        guard let sheet else { return }
        sheet.sheetParent?.endSheet(sheet)
        self.sheet = nil
    }
}
