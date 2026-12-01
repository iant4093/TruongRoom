import Foundation
@testable import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// ADR-115 area review G-J, findings SF-1 and SF-3 (batch B1-I's Lightroom catalog import), and review B-C F1 for
/// Crop to Original (the B1-I keymap pass's command).
@Suite("B1 review: Lightroom import waits and copies, Crop to Original under the lens")
struct B1ReviewLightroomWaitingTests {
    static let builtIn = BuiltInLensCorrection(enabled: false, policy: 1, rule: "sonyInterchangeable")

    // MARK: SF-1 — an offline RAW's built-in lens correction waits for its original

    @Test("SF-1: an offline RAW without a recorded decision waits for its original; online, rendered or decided photos do not")
    func builtInWaits() {
        let waits = LightroomImportPlanner.builtInLensWaits
        #expect(waits(.raw, nil, true, false, nil), "offline RAW: nothing could be resolved, so it waits")
        #expect(!waits(.raw, Self.builtIn, true, false, nil), "a decision is recorded: nothing waits")
        #expect(!waits(.raw, nil, false, false, nil), "online RAW the policy left unchanged (a camera Apple does not correct): nothing waits")
        #expect(!waits(.rendered, nil, true, false, nil), "a rendered file has no built-in correction")
        // A virtual copy waits exactly when its master does.
        var master = LightroomPhotoReport(outcome: .partial)
        master.offline = true
        #expect(!waits(.raw, nil, false, true, master), "the master records no wait")
        master.deferred = [LightroomPhotoReport.builtInLensWaitingEntry]
        #expect(waits(.raw, nil, false, true, master), "the copy of an offline master waits with it")
        #expect(!waits(.raw, nil, false, true, nil), "an unreadable master is not taken for an offline one")
    }

    @Test("SF-1: the waiting entry counts in waitsForOriginal (the relink sheet's 'settings waiting') and fits a report entry")
    func waitingEntryCounts() {
        var report = LightroomPhotoReport(outcome: .partial)
        report.offline = true
        #expect(!report.waitsForOriginal)
        report.deferred = [LightroomPhotoReport.builtInLensWaitingEntry]
        #expect(report.waitsForOriginal)
        #expect(LightroomPhotoReport.builtInLensWaitingEntry.unicodeScalars.count <= 128)
        #expect(LightroomImportPlanner.LensProfile.builtInWhenOnline.unicodeScalars.count <= 128)
        // A stored report round-trips the entry (the relink count decodes the stored form).
        let decoded = try? CanonicalJSON.decode(LightroomPhotoReport.self, from: try CanonicalJSON.encode(report))
        #expect(decoded?.waitsForOriginal == true)
    }

    // MARK: SF-3 — a virtual copy follows its master's decoder

    @Test("SF-3: a pinned master gives its copy the master's pin; an unpinned or missing master gives none")
    func masterPin() throws {
        let asset = AssetID()
        let unpinned = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        #expect(LightroomImportPlanner.masterDecoderPin(unpinned) == nil)
        #expect(LightroomImportPlanner.masterDecoderPin(nil) == nil)
        let pinned = unpinned.pinning(providerID: "apple.coreimage.raw", decoderVersion: "8")
        let pin = try #require(LightroomImportPlanner.masterDecoderPin(pinned))
        #expect(pin == DecoderPin(providerID: "apple.coreimage.raw", decoderVersion: "8"))
        // The copy's baseline with its own Luminance and the master's pin: applied and pinned to the master's decoder.
        let luminance = PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.luminance): .integer(30)])
        let copy = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: luminance, variantID: VariantID(), pin: pin)
        #expect(copy.providerConfig.isPinned && copy.providerConfig.decoderVersion == pinned.providerConfig.decoderVersion)
        #expect(copy.providerConfig.providerID == pinned.providerConfig.providerID)
        #expect(copy.values.noiseReduction[.luminance] == 30)
    }

    // MARK: B-C F1 — Crop to Original under the lens warp

    @Test("F1: Crop to Original with Constrain on and Manual Distortion −50 leaves no fill; inside the tool it is Reset")
    func cropToOriginalUnderLens() throws {
        let width = 6960, height = 4640
        let lens = LensCorrectionValues(manual: LensManualValues.identity.with(.distortion, -50))
        let edited = try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 300, aspect: .free, constrain: true)
        let original = CropEditing.cropToOriginal(edited, sourceWidth: width, sourceHeight: height, lens: lens)
        #expect(original.angleHundredths == 0 && original.aspect == .original && original.constrain)
        #expect(CropFrame(original, sourceWidth: width, sourceHeight: height, lens: lens).isValid(original.rect), "no fill under the lens warp")
        #expect(!original.isFullFrame, "the full frame shows fill under Manual Distortion −50")
        // Constrain off: the whole frame and its fill.
        #expect(CropEditing.cropToOriginal(edited.with(constrain: false), sourceWidth: width, sourceHeight: height, lens: lens).isFullFrame)
        // Inside a session ⌥⇧⌘R is Reset (one rule, one step name).
        var viaCrop = CropSession(variantID: VariantID(), entry: edited, sourceWidth: width, sourceHeight: height)
        var viaReset = viaCrop
        let a = viaCrop.cropToOriginal()
        let b = viaReset.reset()
        #expect(a == b && viaCrop.current == viaReset.current && viaCrop.step == viaReset.step)
    }
}
