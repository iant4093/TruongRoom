import AppKit

/// The Acknowledgements window (S21a; documents 25 and 34): the third-party notices and the full
/// license texts the app bundle carries in `Contents/Resources/Licenses` (GRDB; and libjxl with
/// highway, brotli and skcms when the JPEG XL encoder is built in). It reads the bundle only; it
/// never touches the network. A build without an optional encoder says so at the top.
@MainActor
final class AcknowledgementsWindowController: NSWindowController {
    static let shared = AcknowledgementsWindowController()
    static let folderName = "Licenses"
    static let noticesName = "THIRD-PARTY-NOTICES.md"
    /// One license text is at most this long (the largest bundled one is under 20 KiB).
    static let maximumFileBytes = 1 << 20

    private let textView: NSTextView
    /// Carries the "which encoders are missing" marker for the real-use test. A text view reports its
    /// own text as its accessibility value (and may treat a set value as an edit), so the marker
    /// lives on the scroll view around it.
    private let scrollView: NSScrollView

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Acknowledgements"
        window.identifier = NSUserInterfaceItemIdentifier("acknowledgementsWindow")
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentLayoutRect)
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        // A local until super.init: phase 1 of a class initializer may not read a stored property.
        // Sized to the clip view (a zero frame would stay zero wide under autoresizing).
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.setAccessibilityIdentifier("acknowledgements.body")
        scroll.setAccessibilityIdentifier("acknowledgements.text")
        scroll.documentView = textView
        window.contentView = scroll
        self.textView = textView
        scrollView = scroll
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The text shown: what this build lacks, the notices file, then every license file by name.
    static func text(folder: URL?, missingEncoders: [String]) -> String {
        var sections: [String] = []
        if !missingEncoders.isEmpty {
            sections.append(missingEncoders.joined(separator: "\n"))
        }
        guard let folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else {
            sections.append("The license texts are missing from this build.")
            return sections.joined(separator: "\n\n")
        }
        func read(_ name: String) -> String? {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let data = try? Data(contentsOf: url), data.count <= maximumFileBytes else { return nil }
            return String(data: data, encoding: .utf8)
        }
        if let notices = read(noticesName) { sections.append(notices) }
        for name in names.sorted() where name != noticesName && !name.hasPrefix(".") {
            if let body = read(name) { sections.append("——— \(name) ———\n\n\(body)") }
        }
        return sections.joined(separator: "\n\n")
    }

    func show(missingEncoders: [String]) {
        let folder = Bundle.main.resourceURL?.appending(path: Self.folderName, directoryHint: .isDirectory)
        textView.string = Self.text(folder: folder, missingEncoders: missingEncoders)
        scrollView.setAccessibilityValue(missingEncoders.isEmpty ? "all encoders installed" : missingEncoders.joined(separator: " "))
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
