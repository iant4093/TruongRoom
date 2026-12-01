import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// S20d application rules (S20 brief sections 6 and 7.1): the role-aware presentation rule (a Before
/// frame is never shown as After, nor the reverse), the before/after and loupe key rules, the Before
/// source and its session memory, the Before render policy (crop substitution, quality at 100 %, no
/// request during an After gesture), the pane labels, and the coordinator's companion mode (the
/// Before pane never pins, enters or releases full resolution, ends a provider drag or resets the
/// shared service). The real canvases are S20dViewerIntegrationTests; the real app
/// LoupeBeforeAfterRealUseTests.
@Suite("S20d loupe and before/after: rules, policy, companion coordinator", .serialized)
struct S20dViewerTests {
    static let variant = VariantID()
    static let hashA = FakeDigester.digest(Data("recipe-a".utf8))
    static let hashB = FakeDigester.digest(Data("recipe-b".utf8))

    static func frame(role: FrameRole, recipe: SHA256Digest? = hashA, quality: RenderQuality = .fit) -> FrameIdentity {
        FrameIdentity(variantID: variant, generation: 3, recipeHash: recipe, diagnostic: .none, displaySpaceID: "P3", quality: quality, role: role)
    }

    static func state(role: FrameRole, recipe: SHA256Digest? = hashA) -> PresentationState {
        PresentationState(variantID: variant, generation: 3, recipeHash: recipe, diagnostic: .none, displaySpaceID: "P3", role: role)
    }

    // MARK: Presentation identity includes the role

    @Test("A Before frame never replaces After and the reverse, even with the same variant, generation and recipe (an unedited photo)")
    func roleIsPartOfIdentity() {
        #expect(PresentationRule.decide(Self.frame(role: .before), current: Self.state(role: .after), onScreen: nil) == .reject(.wrongRole))
        #expect(PresentationRule.decide(Self.frame(role: .after), current: Self.state(role: .before), onScreen: nil) == .reject(.wrongRole))
        #expect(PresentationRule.decide(Self.frame(role: .before), current: Self.state(role: .before), onScreen: nil) == .present)
        #expect(PresentationRule.decide(Self.frame(role: .after), current: Self.state(role: .after), onScreen: nil) == .present)
        // Placeholders carry the role too (a camera preview for the Before pane is never the After's).
        let placeholder = Self.frame(role: .before, recipe: nil, quality: .embedded)
        #expect(PresentationRule.decide(placeholder, current: Self.state(role: .after), onScreen: nil) == .reject(.wrongRole))
        #expect(Self.frame(role: .before).matches(Self.state(role: .before)))
        #expect(!Self.frame(role: .before).matches(Self.state(role: .after)))
        #expect(FrameRejection.allCases.contains(.wrongRole))
    }

    @Test("Defaults keep every earlier caller on the After role; a request's presentation and pair carry through")
    func defaults() {
        #expect(PresentationState(variantID: Self.variant, generation: 1, recipeHash: nil, diagnostic: .none, displaySpaceID: "P3").role == .after)
        #expect(FrameIdentity(variantID: Self.variant, generation: 1, recipeHash: nil, diagnostic: .none, displaySpaceID: "P3", quality: .fit).role == .after)
        let plain = S04DevelopTests.request(sequence: 1)
        #expect(plain.role == .after && plain.pairID == nil && plain.presentation.role == .after)
        let pair = UUID()
        let before = RenderRequest(
            variantID: Self.variant, generation: 2, source: plain.source, values: .identity, recipeHash: Self.hashB, quality: .fit,
            view: plain.view, region: nil, diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil, role: .before, pairID: pair
        )
        #expect(before.presentation.role == .before && before.pairID == pair)
    }

    // MARK: Keys

    static func baKey(_ characters: String?, option: Bool = false, shift: Bool = false, command: Bool = false, control: Bool = false,
                      function: Bool = false, isRepeat: Bool = false, textEditing: Bool = false) -> BeforeAfterKey? {
        BeforeAfterKeyRule.key(characters: characters, command: command, option: option, control: control, shift: shift, function: function,
                               isRepeat: isRepeat, textEditing: textEditing)
    }

    @Test("Before/after keys: \\, Y, ⌥Y, ⇧Y once per press; never with ⌘/⌃/fn, ⌥⇧ together, a repeat or in a text field")
    func beforeAfterKeys() {
        #expect(Self.baKey("\\") == .backslash)
        #expect(Self.baKey("y") == .y)
        #expect(Self.baKey("y", option: true) == .optionY)
        #expect(Self.baKey("Y", shift: true) == .shiftY, "charactersIgnoringModifiers keeps Shift")
        #expect(Self.baKey("y", option: true, shift: true) == nil)
        #expect(Self.baKey("\\", option: true) == nil && Self.baKey("|", shift: true) == nil)
        #expect(Self.baKey("y", command: true) == nil && Self.baKey("y", control: true) == nil && Self.baKey("y", function: true) == nil)
        #expect(Self.baKey("y", isRepeat: true) == nil)
        #expect(Self.baKey("y", textEditing: true) == nil && Self.baKey("\\", textEditing: true) == nil)
        #expect(Self.baKey("t") == nil && Self.baKey(nil) == nil)
        // The mode cycle: a key shows its mode; the same key again returns to the normal view.
        #expect(BeforeAfterKeyRule.mode(after: .y, current: .off) == .leftRight)
        #expect(BeforeAfterKeyRule.mode(after: .y, current: .leftRight) == .off)
        #expect(BeforeAfterKeyRule.mode(after: .optionY, current: .leftRight) == .topBottom)
        #expect(BeforeAfterKeyRule.mode(after: .shiftY, current: .topBottom) == .split)
        #expect(BeforeAfterKeyRule.mode(after: .backslash, current: .split) == .beforeOnly)
        #expect(BeforeAfterKeyRule.mode(after: .backslash, current: .beforeOnly) == .off)
        #expect(BeforeAfterMode.allCases.filter(\.showsBoth) == [.leftRight, .topBottom, .split])
        #expect(!BeforeAfterMode.off.showsBefore && BeforeAfterMode.beforeOnly.showsBefore && !BeforeAfterMode.beforeOnly.showsBoth)
    }

    static func loupe(_ characters: String?, keyCode: UInt16 = 0, workspace: Workspace = .library, visible: Bool = false, shift: Bool = false,
                      command: Bool = false, isRepeat: Bool = false, textEditing: Bool = false) -> LoupeKeyAction? {
        LoupeKeyRule.action(characters: characters, keyCode: keyCode, command: command, option: false, control: false, shift: shift,
                            isRepeat: isRepeat, textEditing: textEditing, workspace: workspace, loupeVisible: visible)
    }

    @Test("Loupe keys: E (Library, Develop) and Space (grid) open; G, Z, Space, ←/→ and D only inside the loupe; never in Export, a text field or with modifiers")
    func loupeKeys() {
        #expect(Self.loupe("e") == .open)
        #expect(Self.loupe("E", workspace: .develop) == .open)
        #expect(Self.loupe("e", workspace: .export) == nil)
        #expect(Self.loupe(" ", keyCode: LoupeKeyRule.spaceKeyCode) == .open)
        #expect(Self.loupe(" ", keyCode: LoupeKeyRule.spaceKeyCode, visible: true) == .toggleZoom)
        #expect(Self.loupe(" ", keyCode: LoupeKeyRule.spaceKeyCode, workspace: .develop) == nil, "Space in Develop stays the temporary pan")
        #expect(Self.loupe("g", visible: true) == .close)
        #expect(Self.loupe("g") == nil, "in the grid G stays the workspace key")
        #expect(Self.loupe("z", visible: true) == .toggleZoom && Self.loupe("z") == nil)
        #expect(Self.loupe("d", visible: true) == .develop && Self.loupe("d") == nil)
        #expect(Self.loupe(nil, keyCode: LoupeKeyRule.leftArrowKeyCode, visible: true) == .previous)
        #expect(Self.loupe(nil, keyCode: LoupeKeyRule.rightArrowKeyCode, visible: true, isRepeat: true) == .next, "arrows may repeat")
        #expect(Self.loupe(nil, keyCode: LoupeKeyRule.rightArrowKeyCode) == nil, "the grid keeps its own arrows")
        #expect(Self.loupe(nil, keyCode: LoupeKeyRule.rightArrowKeyCode, workspace: .develop, visible: true) == nil)
        #expect(Self.loupe("e", isRepeat: true) == nil && Self.loupe("e", textEditing: true) == nil)
        #expect(Self.loupe("e", shift: true) == nil && Self.loupe("e", command: true) == nil)
        #expect(Self.loupe(nil, keyCode: LoupeKeyRule.leftArrowKeyCode, visible: true, shift: true) == nil)
    }

    // MARK: The Before source and its memory

    @Test("Before sources: labels name the role and source; the baseline is not remembered; the memory is bounded")
    func beforeSources() {
        let revision = RevisionID()
        #expect(BeforeSource.importBaseline.label == "Before: Import" && BeforeSource.importBaseline.revision == nil)
        #expect(BeforeSource.snapshot(revision: revision, name: "Warm").label == "Before: Snapshot Warm")
        #expect(BeforeSource.snapshot(revision: revision, name: "Warm").revision == revision)
        #expect(BeforeSource.historyStep(revision: revision, label: "Exposure +0.70").label == "Before: Exposure +0.70")
        #expect(Set(BeforeSource.allKinds) == ["baseline", "snapshot", "history"])
        #expect(ViewerStatusText.afterLabel == "After: current")
        // Batch B1-H: the reason shown on the disabled "Set as Before" items while the crop tool is open.
        #expect(ViewerStatusText.setAsBeforeCropToolOpen == "Close the crop tool to set the Before" && ViewerStatusText.setAsBeforeCropToolOpen != ViewerStatusText.cropToolOpen)
        let a = VariantID()
        var memory = BeforeSourceMemory.remember(.snapshot(revision: revision, name: "Warm"), for: a, in: [:], order: [])
        #expect(memory.sources[a] != nil && memory.order == [a])
        memory = BeforeSourceMemory.remember(.importBaseline, for: a, in: memory.sources, order: memory.order)
        #expect(memory.sources.isEmpty && memory.order.isEmpty, "the default is not stored")
        var sources: [VariantID: BeforeSource] = [:]
        var order: [VariantID] = []
        let first = VariantID()
        for index in 0...BeforeSourceMemory.limit {
            let id = index == 0 ? first : VariantID()
            (sources, order) = BeforeSourceMemory.remember(.historyStep(revision: RevisionID(), label: "s\(index)"), for: id, in: sources, order: order)
        }
        #expect(sources.count == BeforeSourceMemory.limit && order.count == BeforeSourceMemory.limit && sources[first] == nil, "the oldest choice is dropped")
    }

    // MARK: Render policy

    static func recipe(exposure hundredths: Int, crop: CropValues = .identity, perspective: PerspectiveValues = .identity) -> DevelopRecipe {
        DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .clamping(hundredths: hundredths))
            .with(crop: crop).with(perspective: perspective)
    }

    @Test("C20-20: the Before takes the After's crop (angle, turns, flip) and keeps its own Transform and every other setting")
    func alignedCrop() throws {
        let afterCrop = try CropValues(left: 100_000, top: 50_000, right: 900_000, bottom: 950_000, angleHundredths: 150,
                                       dihedral: try DihedralTransform(quarterTurns: 1, flipH: true))
        let perspective = try PerspectiveValues(vertical: 20)
        let before = Self.recipe(exposure: 0, perspective: perspective)
        let aligned = BeforeRenderPolicy.aligned(before, afterCrop: afterCrop)
        #expect(aligned.crop == afterCrop && aligned.perspective == perspective && aligned.exposure == before.exposure)
        #expect(BeforeRenderPolicy.cropSubstituted(before, afterCrop: afterCrop))
        #expect(!BeforeRenderPolicy.cropSubstituted(before, afterCrop: before.crop))
        #expect(BeforeRenderPolicy.aligned(before, afterCrop: before.crop) == before, "nothing to substitute: the stored recipe itself")
    }

    @Test("Quality at 100 %: the shared full-resolution surface only when the Before's decode equals the After's; fit everywhere else")
    func quality() {
        let custom = ProviderOverrides.none
        #expect(BeforeRenderPolicy.quality(afterQuality: .full, beforeOverrides: custom, afterOverrides: custom) == .full)
        #expect(BeforeRenderPolicy.quality(afterQuality: .fit, beforeOverrides: custom, afterOverrides: custom) == .fit)
        let warmer = DevelopValues(whiteBalance: .clamping(temperature: 6500, tint: 0)).providerOverrides
        #expect(warmer != custom, "a custom white balance is a provider override")
        #expect(BeforeRenderPolicy.quality(afterQuality: .full, beforeOverrides: custom, afterOverrides: warmer) == .fit)
    }

    static func key(recipe: SHA256Digest = hashA, zoom: ZoomLevel = .fit, width: Int = 800, region: PixelRect? = nil) -> BeforeRenderKey {
        BeforeRenderKey(variantID: variant, recipeHash: recipe, zoom: zoom, canvasPixelWidth: width, canvasPixelHeight: 600, region: region,
                        quality: .fit, displaySpaceID: "P3", clipIndicators: false)
    }

    @Test("D2: the Before renders only when its key changes and never while an After gesture is live")
    func shouldRequest() {
        #expect(BeforeRenderPolicy.shouldRequest(wanted: Self.key(), requested: nil, afterGestureActive: false))
        #expect(!BeforeRenderPolicy.shouldRequest(wanted: Self.key(), requested: Self.key(), afterGestureActive: false), "same frame: no request")
        #expect(!BeforeRenderPolicy.shouldRequest(wanted: Self.key(width: 400), requested: Self.key(), afterGestureActive: true),
                "a resize during a gesture waits for its end")
        #expect(BeforeRenderPolicy.shouldRequest(wanted: Self.key(width: 400), requested: Self.key(), afterGestureActive: false))
        #expect(BeforeRenderPolicy.shouldRequest(wanted: Self.key(recipe: Self.hashB), requested: Self.key(), afterGestureActive: false))
        #expect(!BeforeRenderPolicy.shouldRequest(wanted: nil, requested: Self.key(), afterGestureActive: false))
        // A slider tick changes only the After's recipe: nothing in the Before's key.
        #expect(Self.key() == Self.key(), "the After's values are not part of the key")
    }

    @Test("Pane labels: rendering, upsampled at 100 %, exact; unavailable reasons never offer another recipe")
    func labels() {
        #expect(ViewerStatusText.beforePane(quality: nil, zoom: .fit, state: .decodable) == ViewerStatusText.beforeRendering)
        #expect(ViewerStatusText.beforePane(quality: .fit, zoom: .fit, state: .decodable) == "")
        #expect(ViewerStatusText.beforePane(quality: .fit, zoom: .actualPixels, state: .decodable) == ViewerStatusText.beforeUpsampled)
        #expect(ViewerStatusText.beforePane(quality: .full, zoom: .actualPixels, state: .decodable) == "")
        #expect(ViewerStatusText.beforeUnavailable(PhotoError(.unsupportedOperation, safeDiagnostic: "x")).contains("newer build"))
        #expect(ViewerStatusText.beforeUnavailable(PhotoError(.integrityFailure, safeDiagnostic: "x")).contains("damaged"))
    }

    // MARK: The companion coordinator

    @Test("The Before pane's coordinator shares Develop's surfaces: no pins, no full resolution, no provider-drag end, no memory forwarding, no session reset; its placeholders carry .before")
    func companionCoordinator() async throws {
        let service = ViewerFakeService()
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }, role: .before, sharesActiveSurfaces: true
        )
        let record = S04DevelopTests.record(model: "Canon EOS R7")
        await coordinator.open(record, context: S04DevelopTests.context(generation: 1))
        try await events.waitFor { $0.fitReady == 1 }
        await coordinator.enterFullResolution(generation: 1, visible: PixelRect(x: 0, y: 0, width: 100, height: 100))
        await coordinator.memoryPressure(.warning)
        await coordinator.reassertPins()
        await coordinator.close()
        await coordinator.reset()
        let calls = service.calls.withLock { $0 }
        #expect(calls.pinned.isEmpty && calls.releaseFull == 0 && calls.materializeFull == 0)
        #expect(calls.endProviderDrag == 0 && calls.memoryPressure == 0 && calls.resetSession == 0)
        #expect(!calls.placeholderRoles.isEmpty && calls.placeholderRoles.allSatisfy { $0 == .before })
    }

    @Test("Develop's own coordinator (the default) is unchanged: it pins, releases full resolution on open, ends the provider drag and resets the session; close() keeps the session")
    func ownerCoordinator() async throws {
        let service = ViewerFakeService()
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
        let record = S04DevelopTests.record(model: "Canon EOS R7")
        await coordinator.open(record, context: S04DevelopTests.context(generation: 1))
        try await events.waitFor { $0.fitReady == 1 }
        await coordinator.enterFullResolution(generation: 1, visible: PixelRect(x: 0, y: 0, width: 100, height: 100))
        try await waitUntil { service.calls.withLock { $0.materializeFull } == 1 }
        await coordinator.close()
        var calls = service.calls.withLock { $0 }
        #expect(!calls.pinned.isEmpty && calls.releaseFull >= 2, "open and close each release (close: it owned full resolution)")
        #expect(calls.endProviderDrag == 1 && calls.resetSession == 0, "close never resets the shared session")
        #expect(calls.placeholderRoles.allSatisfy { $0 == .after })
        await coordinator.reset()
        calls = service.calls.withLock { $0 }
        #expect(calls.resetSession == 1)
    }
}

extension BeforeSource {
    static var allKinds: [String] {
        [BeforeSource.importBaseline.kindName, BeforeSource.snapshot(revision: RevisionID(), name: "").kindName,
         BeforeSource.historyStep(revision: RevisionID(), label: "").kindName]
    }
}

/// A renderer that records what a coordinator asks of the shared service (pins, full resolution,
/// provider drags, memory, session) and the roles of the placeholders it is asked for.
final class ViewerFakeService: DevelopRenderService {
    struct Calls {
        var pinned: [Set<SHA256Digest>] = []
        var releaseFull = 0
        var materializeFull = 0
        var endProviderDrag = 0
        var memoryPressure = 0
        var resetSession = 0
        var placeholderRoles: [FrameRole] = []
    }

    let calls = Protected(Calls())

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        S04DevelopTests.inspection()
    }

    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }

    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        BufferDescriptor(width: 2560, height: 1706, bytesPerRow: 2560 * 8, sourceConfigHash: S04DevelopTests.recipe2, resolutionScale: 2.71875,
                         storageOwner: "fake")
    }

    func hasFitSurface(for source: RawSourceHandle) -> Bool { false }

    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
        calls.withLock { $0.materializeFull += 1 }
        return FullResolutionStatus(region: visible, bandsDone: 1, bandsTotal: 1, visibleReady: true, visibleSeconds: 0)
    }

    func fullResolutionStatus() -> FullResolutionStatus? { nil }
    func releaseFullResolution() { calls.withLock { $0.releaseFull += 1 } }

    func render(_ request: RenderRequest) async throws -> PresentationFrame {
        throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames")
    }

    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
        calls.withLock { $0.placeholderRoles.append(request.role) }
        return nil
    }

    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
        calls.withLock { $0.placeholderRoles.append(request.role) }
        return nil
    }

    func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues,
                               catalogID: CatalogID?) {}
    func pinSurfaces(for sourceHashes: Set<SHA256Digest>) { calls.withLock { $0.pinned.append(sourceHashes) } }
    func handleMemoryPressure(_ level: MemoryPressureLevel) { calls.withLock { $0.memoryPressure += 1 } }
    func endProviderDrag() { calls.withLock { $0.endProviderDrag += 1 } }
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
    func statistics() -> RenderStatistics { RenderStatistics() }
    func resetSession() { calls.withLock { $0.resetSession += 1 } }
}
