import Foundation
import PhotoDomain

/// What the Profile row knows about the photo it is shown for (S18b; S18 brief section 5).
public struct CameraProfileContext: Sendable, Hashable {
    public let hasPhoto: Bool
    public let make: String?
    public let model: String?
    /// The provider that decodes the photo (nil until it has been inspected).
    public let providerID: String?
    /// The decoder version the photo resolves: its pin, or the current default when never edited.
    public let decoder: String?
    public let isRendered: Bool
    /// A rendered file's own color profile name ("sRGB IEC61966-2.1"), when known.
    public let renderedProfileName: String?

    public init(hasPhoto: Bool, make: String?, model: String?, providerID: String?, decoder: String?, isRendered: Bool,
                renderedProfileName: String? = nil) {
        self.hasPhoto = hasPhoto
        self.make = make
        self.model = model
        self.providerID = providerID
        self.decoder = decoder
        self.isRendered = isRendered
        self.renderedProfileName = renderedProfileName
    }

    public static let none = CameraProfileContext(hasPhoto: false, make: nil, model: nil, providerID: nil, decoder: nil, isRendered: false)

    /// The context of a Develop photo: its catalog record, its inspection and its recipe.
    public init(record: DevelopSourceRecord?, inspection: RawInspection?) {
        let config = record?.recipe?.providerConfig
        let rendered = config?.isRendered == true || inspection?.isRenderedSource == true
        self.init(
            hasPhoto: record != nil, make: record?.make, model: record?.model, providerID: inspection?.providerID ?? config?.providerID,
            decoder: rendered ? nil : (inspection?.renderingDecoder(for: config) ?? config?.decoderVersion), isRendered: rendered,
            renderedProfileName: nil
        )
    }
}

/// The Profile menu and its status line as values (an `NSPopUpButton` shows them; XCUITest reads
/// them). Built by ``CameraLookStatusText/menu(values:context:catalog:)``: a pure function, so
/// the contents for an R7 RAW, a pinned decoder, another camera, a Tier B RAW and a JPEG are
/// testable without a window (test U-1).
public struct CameraProfileMenuModel: Sendable, Hashable {
    public enum Entry: Sendable, Hashable {
        /// A group header (shown only when the group has an entry; never a placeholder row).
        case header(String)
        case choice(id: String, title: String, selection: CameraLookSelection, isChecked: Bool)
        case separator
        /// A disabled line ("No matched look for Canon EOS R10"; a missing look's name).
        case note(String, isChecked: Bool)
    }

    public let entries: [Entry]
    /// What the closed menu shows.
    public let selectedTitle: String
    /// The line under the menu: "Canon EOS R7 · project-made · unqualified".
    public let statusLine: String
    /// The ⓘ popover.
    public let infoLines: [String]
    /// False when the photo has no profile choice (no photo, a rendered file); `reason` says why.
    public let isEnabled: Bool
    public let reason: String?
    /// The photo's look is missing or damaged: the explicit "Use Apple Native" command is offered.
    public let offersUseNative: Bool
    /// Look files that were found but refused ("… is not offered: its file failed the integrity check").
    public let notices: [String]

    /// The selectable entries, in menu order.
    public var choices: [(id: String, title: String, selection: CameraLookSelection, isChecked: Bool)] {
        entries.compactMap { entry in
            if case .choice(let id, let title, let selection, let isChecked) = entry { return (id, title, selection, isChecked) }
            return nil
        }
    }

    public var headers: [String] {
        entries.compactMap { entry in
            if case .header(let title) = entry { return title }
            return nil
        }
    }
}

/// How Develop leaves the "not rendered" state a camera look put it in (S18a; K-7).
///
/// A render that a look refuses ends in `DevelopSourceState.failed` with one of three codes: the
/// look is not in this copy (`missingProfile`), its file failed the integrity check
/// (`integrityFailure`), or it does not apply to this source — another camera, another provider, a
/// rendered file (`unsupportedOperation`). The refusal belongs to the **recipe**, not to the
/// original: when the user picks Apple native (or undoes, pastes, resets), the next render
/// succeeds. A presented frame that is not a placeholder is always of the current recipe
/// (`PresentationRule`), so it ends the state — for all three codes alike. Any other failure (an
/// unreadable original, a decoder error) is left as it is.
public enum CameraLookRenderRecovery {
    /// The failure codes of a recipe's refusal that a rendered frame of the current recipe ends.
    public static let recipeRefusalCodes: Set<PhotoErrorCode> = [.missingProfile, .integrityFailure, .unsupportedOperation]

    /// The state after a frame was presented: `.decodable` when `state` was a recipe's refusal and
    /// the frame is a real render; nil when the state stays as it is.
    public static func stateAfterPresentedFrame(_ state: DevelopSourceState, isPlaceholder: Bool) -> DevelopSourceState? {
        guard !isPlaceholder, case .failed(let code) = state, recipeRefusalCodes.contains(code) else { return nil }
        return .decodable
    }
}

public enum CameraLookStatusText {
    /// The identifier of the Apple native menu entry.
    public static let nativeEntryID = "native"

    /// The Profile menu for a photo.
    ///
    /// - **Apple native (RAW n):** always, for every RAW. It is the default for every camera.
    /// - **Matched to this camera:** the looks this copy can render for exactly this camera (the
    ///   newest version of each; the photo's own look is listed even when it is an older version).
    /// - **No matched look for <model>:** a disabled line, only when the copy has looks and none
    ///   is for this camera. With no look at all only Apple native is offered and no group is empty.
    /// - A rendered file has no profile choice ("Embedded color profile").
    /// - A look this copy does not have is named, checked and disabled; the status says "Not
    ///   rendered — …" and "Use Apple Native" is offered. It is never shown as Apple native.
    public static func menu(values: CameraLookValues, context: CameraProfileContext, catalog: CameraLookCatalogSnapshot) -> CameraProfileMenuModel {
        let notices = catalog.refused.map(CameraLookText.refusal)
        guard context.hasPhoto else {
            return CameraProfileMenuModel(entries: [], selectedTitle: CameraLookText.nativeName, statusLine: "", infoLines: [], isEnabled: false,
                                          reason: "Open a photo in Develop to choose its profile", offersUseNative: false, notices: notices)
        }
        if context.isRendered {
            let title = context.renderedProfileName.map { "\(CameraLookText.renderedRowText): \($0)" } ?? CameraLookText.renderedRowText
            let reason = CameraLookText.inapplicable(.renderedFile, lookName: "")
            return CameraProfileMenuModel(entries: [.note(title, isChecked: true)], selectedTitle: title, statusLine: reason, infoLines: [reason],
                                          isEnabled: false, reason: reason, offersUseNative: false, notices: notices)
        }
        let resolution = catalog.resolution(for: values)
        var entries: [CameraProfileMenuModel.Entry] = [
            .header(CameraLookText.appleGroupTitle),
            .choice(id: nativeEntryID, title: CameraLookText.nativeTitle(decoder: context.decoder), selection: .native, isChecked: values.isIdentity),
        ]
        var matched = catalog.looks(make: context.make, model: context.model)
        // The photo's own look stays listed when a newer version exists (or it is for another camera
        // and was written by an older rule): the menu never hides what the photo uses.
        if let own = resolution.descriptor, !matched.contains(where: { $0.reference == own.reference }) { matched.append(own) }
        let newestVersions = Dictionary(matched.map { ($0.reference.id, $0.reference.version) }, uniquingKeysWith: max)
        if !matched.isEmpty {
            entries.append(.header(CameraLookText.matchedGroupTitle))
            for look in matched {
                let isNewest = newestVersions[look.reference.id] == look.reference.version
                let title = isNewest ? look.displayName : "\(look.displayName) v\(look.reference.version)"
                entries.append(.choice(id: look.reference.token, title: title, selection: selection(for: look),
                                       isChecked: values.look == look.reference))
            }
        } else if !catalog.looks.isEmpty {
            entries.append(.separator)
            entries.append(.note(CameraLookText.noMatchedLook(model: context.model), isChecked: false))
        }

        switch resolution {
        case .native:
            return CameraProfileMenuModel(
                entries: entries, selectedTitle: CameraLookText.nativeTitle(decoder: context.decoder), statusLine: CameraLookText.nativeStatusLine,
                infoLines: [CameraLookText.nativeInfo, CameraLookText.accuracyDisclaimer], isEnabled: true, reason: nil, offersUseNative: false,
                notices: notices
            )
        case .available(let look):
            let title = newestVersions[look.reference.id] == look.reference.version ? look.displayName : "\(look.displayName) v\(look.reference.version)"
            // The photo's own look does not apply to it (another camera or provider: a recipe written
            // by an older rule, or by hand). The render refuses it (`CameraLookGuard`), so the row says
            // "not rendered" and offers Use Apple Native, exactly as for a look this copy does not
            // have. The render engine's own rule decides (it knows the model, not the make), so the
            // line says so exactly when the canvas does.
            if let reason = CameraLookApplicability.reason(look, make: nil, model: context.model, providerID: context.providerID, isRendered: false) {
                let text = CameraLookText.notRendered(reason, lookName: look.displayName)
                return CameraProfileMenuModel(entries: entries, selectedTitle: "\(title) — not rendered", statusLine: text, infoLines: [text],
                                              isEnabled: true, reason: nil, offersUseNative: true, notices: notices)
            }
            return CameraProfileMenuModel(
                entries: entries, selectedTitle: title, statusLine: CameraLookText.statusLine(look, decoder: context.decoder),
                infoLines: CameraLookText.infoLines(look, decoder: context.decoder), isEnabled: true, reason: nil, offersUseNative: false,
                notices: notices
            )
        case .missing(let reference), .damaged(let reference, _):
            let name = CameraLookText.referenceName(reference)
            let text = CameraLookText.unavailableText(resolution) ?? CameraLookText.missing(reference)
            entries.append(.separator)
            entries.append(.note("\(name) (not in this copy)", isChecked: true))
            return CameraProfileMenuModel(entries: entries, selectedTitle: "\(name) — not rendered", statusLine: text, infoLines: [text],
                                          isEnabled: true, reason: nil, offersUseNative: true, notices: notices)
        }
    }

    /// The selection of a look chosen in the menu (its display name goes into the history step).
    public static func selection(for look: CameraLookDescriptor) -> CameraLookSelection {
        CameraLookSelection(values: CameraLookValues(look: look.reference), displayName: look.displayName)
    }

    /// Why a look cannot be chosen for this photo now, or nil (the menu lists only looks for this
    /// camera; the provider can still differ).
    public static func refusal(_ look: CameraLookDescriptor, context: CameraProfileContext) -> String? {
        // The make is required here: the rule's model-only form is for the render engine, which has no make.
        if !context.isRendered, (context.make ?? "").isEmpty { return CameraLookText.inapplicable(.cameraUnknown, lookName: look.displayName) }
        return CameraLookApplicability.reason(look, make: context.make, model: context.model, providerID: context.providerID, isRendered: context.isRendered)
            .map { CameraLookText.inapplicable($0, lookName: look.displayName) }
    }

    /// The colour part of the coverage line (`develop.coverage`): "Apple native color", or
    /// "Faithful (matched) v1 (unqualified)" with the decoder caveat. For a look this copy does not
    /// have: the not-rendered sentence (it is never described as Apple native).
    public static func coverage(_ resolution: CameraLookResolution, decoder: String?) -> String {
        switch resolution {
        case .native: CameraLookText.nativeCoverage
        case .available(let look): CameraLookText.coverageName(look, decoder: decoder)
        case .missing, .damaged: CameraLookText.unavailableText(resolution) ?? CameraLookText.nativeCoverage
        }
    }

    /// The report text of a skipped Profile row (`profile.cameraLook:<reason>`), or nil for
    /// another row's note. Batch notes are tokens, so the sentence names the reason, not the look.
    public static func noteText(_ note: String) -> String? {
        let prefix = SettingsItemID.cameraProfile.rawValue + ":"
        guard note.hasPrefix(prefix) else { return nil }
        switch String(note.dropFirst(prefix.count)) {
        case CameraLookInapplicableReason.renderedFile.token: return "Profile skipped: camera looks apply to RAW files"
        case CameraLookInapplicableReason.otherCamera(lookCamera: "").token: return "Profile skipped: the copied look is for another camera"
        case CameraLookInapplicableReason.cameraUnknown.token: return "Profile skipped: this photo's camera is not recorded"
        case CameraLookInapplicableReason.otherProvider.token: return "Profile skipped: the copied look was fitted on another RAW decoder provider"
        case CameraDefaultDecision.lookUnavailableReason: return "Profile skipped: this copy of TruongRoom does not include the copied look"
        // Batch B1-J: the camera part of the import-defaults step left the Profile row alone.
        case CameraDefaultDecision.noDefaultReason: return "Profile unchanged: no camera default is set for this camera"
        case CameraDefaultDecision.statedAtImportReason: return "Profile kept: it was set at import"
        case CameraDefaultDecision.renderedReason: return "Profile skipped: camera looks apply to RAW files"
        case CameraDefaultDecision.noRecordReason: return "Profile skipped: this photo's camera is not recorded"
        default: return "Profile skipped"
        }
    }

    /// The reason text of a defaults-batch skip token, or nil for another batch's token.
    public static func defaultsSkipText(_ reason: String) -> String? {
        switch reason {
        case CameraDefaultDecision.noDefaultReason: "no camera default is set for this camera"
        case CameraDefaultDecision.lookUnavailableReason: "the default look is not in this copy of TruongRoom"
        case CameraDefaultDecision.renderedReason, CameraLookInapplicableReason.renderedFile.token: "camera looks apply to RAW files"
        case CameraDefaultDecision.noRecordReason: "the photo's camera is not recorded"
        case CameraDefaultDecision.statedAtImportReason: "the photo's profile was set at import, so the camera default was left out"
        case CameraLookInapplicableReason.otherProvider.token: "the default look was fitted on another RAW decoder provider"
        // The import-defaults step's own reasons have one wording, ImportDefaultsScope.text (batch B1-J follow-up).
        case ImportDefaultsScope.editedSinceImportReason: ImportDefaultsScope.text(for: reason)
        default: nil
        }
    }
}
