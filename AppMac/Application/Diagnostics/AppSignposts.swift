import os

/// The app-side `os_signpost` categories of S07 (brief 4.1). Intervals are always compiled in and
/// cheap when not recorded; field values are opaque IDs and numbers, never paths (docs/34:47).
enum AppSignposts {
    static let subsystem = "app.truongroom.TruongRoom"
    /// `input` (NSEvent ts → request), `request→frame`, `present`, `draw` (incl. the
    /// `currentDrawable` wait), event `presented`.
    static let develop = OSSignposter(subsystem: subsystem, category: "develop")
    /// Main-actor handlers: Develop events, slider callbacks, `requestRender`, accessibility and
    /// preview-label updates, filmstrip scroll.
    static let main = OSSignposter(subsystem: subsystem, category: "main")
    /// S19a (S19 brief 3.4): `library.query` (the reader-pool query of a filter, sort or reload)
    /// and `library.apply` (the displayed order applied to the grid and the strips).
    static let library = OSSignposter(subsystem: subsystem, category: "library")
}
