import CoreImage
import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// G3 imaging half: `DevelopGraph` is graph v3 with every slot declared in execution order, each
/// compiled to a node or to nothing (an exact bypass). In this build only the exposure and
/// Basic tone slots can hold a node; the others are absent whatever the values are.
@Suite("G3 imaging: graph v3 slots, compiled nodes, v1/v2 recipes under v3")
struct G3GraphSlotTests {
    static let slots = [
        "providerDecode", "lensVignette", "cameraLook", "exposure", "sceneStage", "dehaze", "detailBand", "basicTone", "presence",
        "toneCurve", "colorMixer", "colorGrade", "sharpen", "geometry", "defringe", "postCropVignette", "grain",
    ]

    @Test("DevelopGraph is version 3 and declares the seventeen slots in execution order")
    func declaration() {
        #expect(DevelopGraph.version == 3 && DevelopGraph.version == DevelopRecipe.currentGraphVersion)
        #expect(DevelopGraph.slots.map(\.name) == Self.slots)
        #expect(DevelopGraph.slots == GraphSlot.allCases && DevelopGraph.Slot.exposure == GraphSlot.exposure)
        #expect(DevelopGraph.slots == DevelopGraph.slots.sorted())
    }

    @Test("compile: every slot is present in order; only exposure and Basic tone can hold a node; identity is absent")
    func compile() throws {
        let tone = try BasicToneValues(contrast: 12, whites: 9)
        let exposure = ExposureValue.clamping(hundredths: 37)
        let cases: [(ExposureValue, BasicToneValues, [DevelopGraph.Node])] = [
            (.zero, .identity, []),
            (exposure, .identity, [.exposure(hundredths: 37)]),
            (.zero, tone, [.basicTone(tone)]),
            (exposure, tone, [.exposure(hundredths: 37), .basicTone(tone)]),
        ]
        for (ev, values, nodes) in cases {
            let compiled = DevelopGraph.compile(DevelopValues(exposure: ev, basicTone: values))
            #expect(compiled.map(\.slot) == GraphSlot.allCases, "every slot, in order")
            #expect(compiled.compactMap(\.node) == nodes && DevelopGraph.nodes(DevelopValues(exposure: ev, basicTone: values)) == nodes)
            for slot in compiled where slot.slot != .exposure && slot.slot != .basicTone {
                #expect(slot.node == nil, "\(slot.slot) has no node in this build")
            }
            let exposureNode: DevelopGraph.Node? = ev.isIdentity ? nil : DevelopGraph.Node.exposure(hundredths: ev.hundredths)
            let toneNode: DevelopGraph.Node? = values.isIdentity ? nil : DevelopGraph.Node.basicTone(values)
            #expect(compiled[GraphSlot.exposure.rawValue].slot == .exposure && compiled[GraphSlot.exposure.rawValue].node == exposureNode)
            #expect(compiled[GraphSlot.basicTone.rawValue].slot == .basicTone && compiled[GraphSlot.basicTone.rawValue].node == toneNode)
        }
    }

    @Test("A slot whose operations are all unavailable never compiles to a node (300 random value sets)")
    func unavailableSlotsStayAbsent() throws {
        let unavailable = GraphSlot.allCases.filter { slot in
            GraphRegistry.entries.filter { $0.slot == slot }.allSatisfy { !$0.isAvailable }
        }
        // S08: the provider-decode slot has an available operation (whiteBalance), which is a
        // decode override and never a node (checked below for every value set).
        // S13: the sharpen slot has an available operation too (its node is S13OperatorTests' subject;
        // here its values stay at their defaults, so it compiles to nothing).
        // S14: so does the detailBand slot (S14DetailBandOperatorTests; at its defaults here).
        // S10 filled the presence and colorMixer slots and S11 the toneCurve slot, S12 the colorGrade slot, S15 the postCropVignette and grain slots: 16 slots, 12 with an available operation.
        // S17b filled the lensVignette slot, S18a the cameraLook slot and S17d the defringe slot (batch B1-J; their nodes are
        // their own suites' subject; at identity here they compile to nothing): 16 slots, 15 with an available operation;
        // ADR-130 filled the dehaze slot: every slot has an available operation (at identity here, no node).
        #expect(!unavailable.contains(.lensVignette) && !unavailable.contains(.cameraLook) && !unavailable.contains(.defringe))
        // ADR-140 (scaffold): the scene stage is the only slot of no kind (postCropVignette version 2 runs there via
        // `alsoIn`), and no line compiles a node into it in this build. ADR-130 made dehaze available.
        #expect(unavailable == [.sceneStage] && !unavailable.contains(.exposure) && !unavailable.contains(.basicTone)
            && !unavailable.contains(.providerDecode) && !unavailable.contains(.sharpen) && !unavailable.contains(.detailBand)
            && !unavailable.contains(.dehaze))
        #expect(!unavailable.contains(.presence) && !unavailable.contains(.colorMixer) && !unavailable.contains(.toneCurve))
        #expect(!unavailable.contains(.colorGrade))
        #expect(!unavailable.contains(.postCropVignette) && !unavailable.contains(.grain))
        #expect(!unavailable.contains(.geometry)) // S16: crop
        var state: UInt64 = 0x6733_0004
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        for _ in 0..<300 {
            let tone = try BasicToneValues(contrast: next() % 201 - 100, whites: next() % 201 - 100, blacks: next() % 201 - 100)
            let balance: WhiteBalanceSetting = next() % 2 == 0 ? .asShot : .clamping(temperature: 2000 + next() % 48001, tint: next() % 301 - 150)
            let values = DevelopValues(exposure: .clamping(hundredths: next() % 1001 - 500), basicTone: tone, whiteBalance: balance)
            let compiled = DevelopGraph.compile(values)
            #expect(compiled[GraphSlot.providerDecode.rawValue].node == nil, "white balance is a decode override, never a node")
            #expect(DevelopGraph.nodes(values) == compiled.compactMap(\.node))
            for slot in compiled where unavailable.contains(slot.slot) {
                #expect(slot.node == nil, "\(slot.slot)")
            }
            // The compiled nodes follow the slot order.
            let slotsWithNodes = compiled.filter { $0.node != nil }.map(\.slot)
            #expect(slotsWithNodes == slotsWithNodes.sorted())
        }
    }

    @Test("T-V3 (render half): the graph takes values, not versions — identity returns the input, exposure-only is the S04 path bit for bit")
    func olderRecipesRenderIdentically() throws {
        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        // A recipe with no operation (any graph version): no node, the input object itself.
        #expect(DevelopGraph.compile(DevelopValues(exposure: .zero, basicTone: .identity)).allSatisfy { $0.node == nil })
        #expect(try DevelopGraph.apply(DevelopValues(exposure: .zero, basicTone: .identity), to: image) === image)
        // A graph-1 recipe (exposure only) under the v3 code path equals the S04 exposure path.
        let exposure = ExposureValue.clamping(hundredths: 250)
        let current = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: .identity), to: image),
                                         context: S04ExposureAndKernelTests.floatContext, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        let s04 = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image),
                                     context: S04ExposureAndKernelTests.floatContext, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        #expect(zip(current, s04).allSatisfy { $0.bitPattern == $1.bitPattern })
    }

    @Test("The graph takes the one values carrier: identity values compile to no node; the carrier's fields are the nodes' values")
    func valuesCarrier() throws {
        #expect(DevelopGraph.nodes(.identity).isEmpty && DevelopGraph.nodes(DevelopValues()).isEmpty)
        let tone = try BasicToneValues(contrast: -20, blacks: 15)
        var values = DevelopValues.identity
        values.basicTone = tone
        #expect(DevelopGraph.nodes(values) == [.basicTone(tone)])
        values.exposure = .clamping(hundredths: -75)
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: -75), .basicTone(tone)])
        // Without the kernel library the tone node is an error, never a skip; exposure alone needs none.
        let image = Pixels.image([0.1, 0.2, 0.3, 1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil) }?.code == .resourceUnavailable)
        let exposureOnly = DevelopValues(exposure: .clamping(hundredths: -75))
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(exposureOnly, to: image, kernels: nil) } == nil)
        // preflight refuses the same values without an image (export checks it before the provider render).
        #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(exposureOnly, kernels: nil) } == nil)
        #expect(caughtPhotoError { try DevelopGraph.preflight(.identity, kernels: nil) } == nil)
        let supplied = PhotoError(.resourceUnavailable, safeDiagnostic: "no imaging kernel library was supplied")
        #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil, kernelError: supplied) }?.safeDiagnostic
            == "no imaging kernel library was supplied")
        // S09b: Highlights and Shadows are tone values like the others (a node that needs the kernels).
        for field in [ToneField.highlights, .shadows] {
            let local = DevelopValues(basicTone: BasicToneValues.identity.with(field, 10))
            #expect(DevelopGraph.nodes(local) == [.basicTone(local.basicTone)], "\(field)")
            #expect(caughtPhotoError { try DevelopGraph.preflight(local, kernels: nil) }?.code == .resourceUnavailable, "\(field)")
        }
    }

    @Test("The slot table in DevelopGraph's doc comment lists the registry's slots, kinds and owners")
    func commentTable() throws {
        let source = try String(
            contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Graph/DevelopGraph.swift"), encoding: .utf8
        )
        // Rows look like: /// | slot | `kind`, `kind` … | owner, owner | this build |
        var rows: [(slot: String, kinds: String, owners: String)] = []
        for line in source.split(separator: "\n") where line.hasPrefix("/// | ") {
            let cells = line.dropFirst(5).split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 4, cells[0] != "Slot", !cells[0].hasPrefix("---") else { continue }
            rows.append((cells[0], cells[1], cells[2]))
        }
        #expect(rows.map { $0.slot } == GraphSlot.allCases.map(\.name))
        for (row, slot) in zip(rows, GraphSlot.allCases) {
            for kind in GraphRegistry.kinds(in: slot) {
                #expect(row.kinds.contains("`\(kind.rawValue)`"), "\(slot) row names \(kind.rawValue)")
            }
            for entry in GraphRegistry.entries where entry.slot == slot {
                #expect(row.owners.contains(entry.owner), "\(slot) row names the owner \(entry.owner)")
            }
        }
    }
}
