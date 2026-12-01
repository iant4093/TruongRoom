import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Manage Lens Rules… (S17 brief section 9 item 5; ADR-054 item 4: app-wide). Lists the rules in
/// order (the first matching rule wins), lets the user rename one, change its default aperture,
/// switch its Enable default, or delete it. **Editing a rule never rewrites existing photos**:
/// re-applying is one Library batch (Photo ▸ Develop Settings ▸ Apply Lens Defaults to Selected).
@MainActor
@Observable
final class LensRulesEditorModel: Identifiable {
    let id = UUID()
    private(set) var rules: [LensRule] = []
    var message = ""
    @ObservationIgnored private let resolver: any LensCorrectionResolving
    @ObservationIgnored private let ledger: FrameLedger?

    init(resolver: any LensCorrectionResolving, ledger: FrameLedger?) {
        self.resolver = resolver
        self.ledger = ledger
    }

    /// `rule-` and 12 lowercase hexadecimal digits.
    static func newRuleID() -> String {
        "rule-" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    func load() {
        Task { [weak self] in
            guard let self else { return }
            self.rules = await self.resolver.rules().rules
        }
    }

    private func save(_ updated: [LensRule], action: String, rule: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.resolver.saveRules(try LensRules(rules: updated))
                self.rules = updated
                self.message = "Saved. Existing photos are unchanged; apply the rules to selected photos to update them."
                self.ledger?.record("lensRule", ["action": action, "rule": rule, "count": updated.count])
            } catch {
                self.message = "Not saved: \((error as? PhotoError)?.safeDiagnostic ?? "unknown error")"
                NSSound.beep()
            }
        }
    }

    func delete(_ rule: LensRule) {
        save(rules.filter { $0.id != rule.id }, action: "delete", rule: rule.id)
    }

    func rename(_ rule: LensRule, to name: String) {
        guard let edited = try? rule.edited(name: name) else { return NSSound.beep() }
        save(rules.map { $0.id == rule.id ? edited : $0 }, action: "rename", rule: rule.id)
    }

    func setAperture(_ rule: LensRule, text: String) {
        guard let fNumber = LensCommands.fNumber(from: text),
              let assignment = try? LensRuleAssignment(
                  profileKey: rule.assignment.profileKey, profileSource: rule.assignment.profileSource, profileVersion: rule.assignment.profileVersion,
                  focalMM: rule.assignment.focalMM, defaultFNumber: fNumber, defaultDistanceM: rule.assignment.defaultDistanceM
              ),
              let edited = try? rule.edited(assignment: assignment)
        else { return NSSound.beep() }
        save(rules.map { $0.id == rule.id ? edited : $0 }, action: "aperture", rule: rule.id)
    }

    func setEnable(_ rule: LensRule, _ on: Bool) {
        guard let edited = try? rule.edited(enable: on) else { return NSSound.beep() }
        save(rules.map { $0.id == rule.id ? edited : $0 }, action: "enable", rule: rule.id)
    }

    static func matchText(_ rule: LensRule) -> String {
        let lens: String = switch rule.match.lens {
        case .noLensData: "no lens data"
        case .exactModel(let model): "lens \"\(model)\""
        }
        return "\(rule.match.cameraMake) \(rule.match.cameraModel) · \(lens)"
    }

    static func assignmentText(_ rule: LensRule) -> String {
        let source = rule.assignment.profileSource == .userLCP ? "imported LCP" : "Lensfun"
        let aperture = rule.assignment.defaultFNumber.map { "f/\(LensAssignSheetModel.format($0))" } ?? "no default aperture"
        return "\(source) · \(LensAssignSheetModel.format(rule.assignment.focalMM)) mm · \(aperture) · version \(rule.version)"
    }
}

struct LensRulesEditor: View {
    @Bindable var model: LensRulesEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var apertureDrafts: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Lens Rules").font(.headline)
            Text("Rules assign a lens to photos at import and through Apply Lens Defaults. They are shared by all catalogs on this Mac. Editing a rule never changes existing photos.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.rules.isEmpty {
                Text("No lens rules. Create one from Assign Lens… (\"All photos from this camera with no lens data\").")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("develop.lens.rules.empty")
            }
            ForEach(Array(model.rules.enumerated()), id: \.element.id) { index, rule in
                VStack(alignment: .leading, spacing: 4) {
                    Text(rule.name).font(.body.weight(.medium))
                    Text(LensRulesEditorModel.matchText(rule)).font(.caption)
                    Text(LensRulesEditorModel.assignmentText(rule)).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Toggle("Enable corrections", isOn: Binding(get: { rule.enable }, set: { model.setEnable(rule, $0) }))
                            .toggleStyle(.checkbox)
                        TextField("f/", text: Binding(get: { apertureDrafts[rule.id] ?? "" }, set: { apertureDrafts[rule.id] = $0 }))
                            .frame(width: 54)
                            .onSubmit { model.setAperture(rule, text: apertureDrafts[rule.id] ?? "") }
                            .accessibilityIdentifier("develop.lens.rules.aperture.\(index)")
                        Spacer()
                        Button("Delete") { model.delete(rule) }
                            .accessibilityIdentifier("develop.lens.rules.delete.\(index)")
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
                // a static-text fact behind the group, under the group's identifier.
                .background {
                    Color.clear
                        .accessibilityElement()
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityIdentifier("develop.lens.rules.row.\(index)")
                        .accessibilityValue("\(rule.id) version=\(rule.version) fNumber=\(rule.assignment.defaultFNumber ?? 0)")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("develop.lens.rules.row.\(index).group")
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption).accessibilityIdentifier("develop.lens.rules.message")
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("develop.lens.rules.done")
            }
        }
        .padding(16)
        .frame(width: 560)
        // As every sheet root: contain the children first, or SwiftUI gives every child the root's identifier (S17b
        // campaign sheet scan; the Assign Lens sheet's 77457119).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.lens.rules")
    }
}
