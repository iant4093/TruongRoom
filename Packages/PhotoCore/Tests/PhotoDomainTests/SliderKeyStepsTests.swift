import PhotoDomain
import Testing

/// ADR-098 results item 1: the selected slider's plain and Shift steps follow Lightroom Classic
/// (observed on the user's Lightroom installation: Exposure 0.10 / 0.33, Contrast 5 / 20, Tint 5 / 20,
/// Temperature 50 / 200 K). Rows that were not observed follow the same pattern (4× on a 5-unit row).
@Suite("Slider key steps (ADR-098 item 1)")
struct SliderKeyStepsTests {
    @Test("Shift is 4x the plain step of a 5-unit row: 5 -> 20")
    func fiveUnitRows() {
        #expect(SliderKeySteps.shiftMultiplier == 4)
        #expect(SliderKeySteps.large(5) == 20)
        // Basic tone (Contrast observed), Tint (observed), Presence, Noise Reduction, Sharpening.
        #expect(BasicToneValues.keyboardStep == 5 && SliderKeySteps.large(BasicToneValues.keyboardStep) == 20)
        #expect(WhiteBalanceSetting.tintKeyboardStep == 5 && SliderKeySteps.large(WhiteBalanceSetting.tintKeyboardStep) == 20)
        #expect(DetailBandValues.keyboardStep == 5 && SliderKeySteps.large(DetailBandValues.keyboardStep) == 20)
        #expect(NoiseReductionValues.keyboardStep == 5 && SliderKeySteps.large(NoiseReductionValues.keyboardStep) == 20)
        for field in [SharpenField.amount, .detail, .masking] {
            #expect(field.keyboardStep == 5 && SliderKeySteps.large(field.keyboardStep) == 20, "\(field)")
        }
    }

    @Test("B1-B rows (not observed; the same 4x pattern): presence and mixer, effects, region rows, colour grading 5 -> 20")
    func batchB1BRows() {
        for step in [PresenceValues.keyboardStep, ColorMixerValues.keyboardStep, GrainValues.keyboardStep, VignetteValues.keyboardStep,
                     ParametricCurveValues.keyboardStep, ColorGradeValues.keyboardStep] {
            #expect(step == 5 && SliderKeySteps.large(step) == 20)
        }
    }

    @Test("B1-C rows: Transform 5 -> 20 (offsets 5.0 -> 20.0), Rotate 0.5 -> 2.5 degrees, crop Angle 0.1 -> 0.5 degrees")
    func batchB1CRows() {
        for field in [PerspectiveField.vertical, .horizontal, .aspect, .scale] {
            #expect(field.keyboardStep == 5 && field.largeKeyboardStep == 20, "\(field)")
        }
        for field in [PerspectiveField.x, .y] {
            #expect(field.keyboardStep == 50 && field.largeKeyboardStep == 200, "\(field) in tenths")
        }
        #expect(PerspectiveField.rotate.keyboardStep == 5 && PerspectiveField.rotate.largeKeyboardStep == 25, "Rotate keeps its documented 5x")
        #expect(CropValues.keyboardStepHundredths == 10 && CropValues.largeKeyboardStepHundredths == 50)
    }

    @Test("B1-J Defringe rows: a hue endpoint 5 -> 20; Amount (step 1 on 0...20) keeps 1 -> 5")
    func defringeRows() {
        for field in DefringeField.displayOrder {
            switch field {
            case .purpleAmount, .greenAmount: #expect(field.keyboardStep == 1 && field.largeKeyboardStep == 5, "\(field)")
            default: #expect(field.keyboardStep == 5 && field.largeKeyboardStep == 20, "\(field)")
            }
        }
    }

    @Test("Exposure: 0.10 EV plain, 0.33 EV with Shift (observed)")
    func exposure() {
        #expect(SliderKeySteps.exposureStepHundredths == 10)
        #expect(SliderKeySteps.exposureLargeStepHundredths == 33)
    }

    @Test("Sharpening Radius keeps its documented 2x ratio: 0.5 px plain, 1.0 px with Shift")
    func radius() {
        #expect(SharpenField.radius.keyboardStep == 5)
        #expect(SliderKeySteps.sharpenRadiusLargeStepTenths == 10)
    }

    @Test("Temperature: Shift is four 2-mired steps, about 200 K at 5000 K (Lightroom: 50 / 200 K)")
    func temperature() {
        #expect(SliderKeySteps.temperatureLargeStepCount == 4)
        let up = (0..<SliderKeySteps.temperatureLargeStepCount).reduce(5000) { kelvin, _ in
            WhiteBalanceScale.stepped(kelvin: kelvin, direction: 1, fine: false)
        }
        let down = (0..<SliderKeySteps.temperatureLargeStepCount).reduce(5000) { kelvin, _ in
            WhiteBalanceScale.stepped(kelvin: kelvin, direction: -1, fine: false)
        }
        // Four 2-mired steps, each rounded to a whole kelvin: 5210 K and 4806 K, within 10 K of Lightroom's ±200 K.
        #expect(up == 5210)
        #expect(down == 4806)
        #expect(abs(up - 5000 - 200) <= 10 && abs(5000 - down - 200) <= 10)
        // The plain step stays one 2-mired step (≈ 50 K at 5000 K).
        #expect(WhiteBalanceScale.stepped(kelvin: 5000, direction: 1, fine: false) == 5051)
    }
}
